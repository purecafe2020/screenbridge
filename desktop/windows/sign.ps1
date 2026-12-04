# Sign every executable in the Windows Release folder.
#
# LOCAL / LEGACY USE ONLY - see docs/code-signing.md first.
# Since 2023-06-01 CA/B Forum requires all publicly trusted code signing keys
# to live in hardware (FIPS 140-2 L2+) or an HSM, so CAs no longer deliver .pfx.
# A self-signed .pfx does NOT clear SmartScreen warnings.
# For public releases prefer SignPath Foundation (free for OSS) in CI.
# This script is kept for local/legacy/self-signed signing scenarios.
#
# Usage (legacy PFX / OV certificate):
#   powershell -NoProfile -ExecutionPolicy Bypass -File sign.ps1 -PfxPath "C:\certs\my.pfx" -PfxPassword "..."
#
# For an EV certificate on a hardware token, signtool needs /csp /k /n
# instead of /f /p - see docs/code-signing.md.
# ASCII only: Windows PowerShell 5.1 reads .ps1 as ANSI without a BOM.

param(
    [Parameter(Mandatory = $true)][string]$PfxPath,
    [string]$PfxPassword = "",
    [string]$TimestampServer = "http://timestamp.digicert.com"
)

$ErrorActionPreference = "Stop"

$release = "C:\Users\jlcgg\Documents\Loomy Workspace\ScreenBridge\apps\mobile\build\windows\x64\runner\Release"
if (-not (Test-Path $release)) { throw "Release folder not found: $release" }
if (-not (Test-Path $PfxPath)) { throw "Certificate not found: $PfxPath" }

# Find signtool.exe from Windows SDK
$signtool = Get-ChildItem "C:\Program Files (x86)\Windows Kits\10\bin" -Recurse -Filter "signtool.exe" -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match "\\x64\\" } |
    Select-Object -First 1 -ExpandProperty FullName
if (-not $signtool) { throw "signtool.exe not found. Install Windows SDK / Build Tools." }

Write-Host ("signtool: " + $signtool)

$files = Get-ChildItem $release -Recurse -Include "*.exe", "*.dll"
foreach ($f in $files) {
    Write-Host ("signing " + $f.Name)
    if ($PfxPassword) {
        & $signtool sign /f $PfxPath /p $PfxPassword /tr $TimestampServer /td sha256 /fd sha256 $f.FullName
    } else {
        & $signtool sign /f $PfxPath /tr $TimestampServer /td sha256 /fd sha256 $f.FullName
    }
    if ($LASTEXITCODE -ne 0) { throw ("sign failed: " + $f.FullName) }
}

Write-Host "=== verify ==="
foreach ($f in $files) {
    $s = Get-AuthenticodeSignature -FilePath $f.FullName
    Write-Host ("{0}: {1}" -f $f.Name, $s.Status)
}
