# verify-host.ps1
#
# Verify a real ScreenBridge Host (Android TV / projector) from a PC on the same LAN.
# Runs the full Protocol v1 chain against the device and saves a real screenshot.
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File verify-host.ps1 -TargetHost 192.168.1.23 -Pin 123456
#   powershell -NoProfile -ExecutionPolicy Bypass -File verify-host.ps1 -TargetHost 192.168.1.23 -Pin 123456 -Port 8710 -Duration 3
#
# ASCII only on purpose: Windows PowerShell 5.1 reads .ps1 as ANSI without a BOM.

param(
    [Parameter(Mandatory = $true)][string]$TargetHost,
    [Parameter(Mandatory = $true)][string]$Pin,
    [int]$Port = 8710,
    [int]$Duration = 3,
    [string]$OutDir = "."
)

$ErrorActionPreference = "Continue"
$base = "http://${TargetHost}:${Port}"
if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null }
$stamp = Get-Date -Format "yyyyMMdd_HHmmss"
$png = Join-Path $OutDir "tv_capture_$stamp.png"

$results = @()
function Add-Result($item, $expect, $actual, $pass) {
    $script:results += [pscustomobject]@{ Item = $item; Expect = $expect; Actual = $actual; Pass = $pass }
}

Write-Host ""
Write-Host "=== ScreenBridge Host verification ===" -ForegroundColor Yellow
Write-Host "target: $base"

# 1) info -------------------------------------------------------------------
Write-Host ""
Write-Host "--- 1. GET /v1/info ---" -ForegroundColor Cyan
$infoRaw = & curl.exe -sS -m 8 "$base/v1/info" 2>&1 | Out-String
if (-not $infoRaw.TrimStart().StartsWith("{")) {
    Write-Host "FAILED: no JSON response. Raw output:" -ForegroundColor Red
    Write-Host $infoRaw
    Write-Host ""
    Write-Host "Check: TV and PC on the same subnet? Service switched on? Port $Port right?"
    exit 1
}
Write-Host $infoRaw.Trim()
$info = $infoRaw | ConvertFrom-Json
Add-Result "info.protocol" "1" "$($info.protocol)" ($info.protocol -eq 1)
Add-Result "info.name" "non-empty" "$($info.name)" (-not [string]::IsNullOrWhiteSpace($info.name))
if ($info.monitors) {
    $m = $info.monitors[0]
    Add-Result "info.monitors" ">=1" "$($info.monitors.Count) -> $($m.width)x$($m.height)" ($info.monitors.Count -ge 1)
}
else {
    Add-Result "info.monitors" ">=1" "none" $false
}

# 2) unauth frame -----------------------------------------------------------
Write-Host ""
Write-Host "--- 2. frame without token (expect 401) ---" -ForegroundColor Cyan
$code = & curl.exe -s -o NUL -w "%{http_code}" -m 8 "$base/v1/frame"
Write-Host "HTTP=$code"
Add-Result "frame without token" "401" $code ($code -eq "401")

# 3) pair -------------------------------------------------------------------
Write-Host ""
Write-Host "--- 3. POST /v1/pair ---" -ForegroundColor Cyan
$bodyFile = Join-Path $env:TEMP "sb_pair_body.json"
"{""pin"":""$Pin"",""client"":{""name"":""pc-verify""}}" | Set-Content -Path $bodyFile -Encoding ASCII
$pairRaw = & curl.exe -sS -m 8 -X POST -H "Content-Type: application/json" --data-binary "@$bodyFile" "$base/v1/pair" 2>&1 | Out-String
Remove-Item $bodyFile -Force -ErrorAction SilentlyContinue
Write-Host $pairRaw.Trim()
$token = $null
if ($pairRaw -match '"token"\s*:\s*"([^"]+)"') { $token = $matches[1] }
Add-Result "pair returns token" "64 hex" $(if ($token) { "$($token.Length) chars" } else { "none" }) ([bool]$token)

if (-not $token) {
    Write-Host ""
    Write-Host "Pairing failed. If the TV shows a PIN, check it matches. If PIN_LOCKED, wait 5 minutes." -ForegroundColor Red
    Write-Host "================ REPORT ================" -ForegroundColor Yellow
    $results | Format-Table -AutoSize Item, Expect, Actual, Pass | Out-String -Width 120 | Write-Host
    exit 2
}

# 4) single frame -----------------------------------------------------------
Write-Host ""
Write-Host "--- 4. GET /v1/frame (real screen) ---" -ForegroundColor Cyan
$hdr = Join-Path $env:TEMP "sb_hdr.txt"
$t1 = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
$stat = & curl.exe -s -m 20 -D $hdr -o $png -w "%{http_code}|%{size_download}|%{time_total}" -H "Authorization: Bearer $token" "$base/v1/frame?format=png"
$t2 = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
$p = $stat.ToString().Split('|')
Write-Host "http=$($p[0]) bytes=$($p[1]) time_total=$($p[2])s"

$ts = 0
$tsLine = (Get-Content $hdr -ErrorAction SilentlyContinue | Select-String "X-SB-Ts:")
if ($tsLine) { $ts = [int64](($tsLine.ToString() -replace "[^0-9]", "")) }
$e2e = if ($ts -gt 0) { $t2 - $ts } else { -1 }
Write-Host "end-to-end latency (incl. LAN): $e2e ms"
Remove-Item $hdr -Force -ErrorAction SilentlyContinue

Add-Result "frame HTTP" "200" $p[0] ($p[0] -eq "200")
if (($p[0] -eq "200") -and (Test-Path $png)) {
    $bytes = [System.IO.File]::ReadAllBytes($png)
    $magic = ($bytes[0..7] | ForEach-Object { $_.ToString('X2') }) -join ' '
    Add-Result "PNG signature" "89 50 4E 47 0D 0A 1A 0A" $magic ($magic -eq "89 50 4E 47 0D 0A 1A 0A")
    Add-Result "frame size" "> 1KB" "$([math]::Round($bytes.Length/1KB)) KB" ($bytes.Length -gt 1KB)
    Add-Result "e2e latency" "< 500ms" "$e2e ms" (($e2e -ge 0) -and ($e2e -lt 500))

    Add-Type -AssemblyName System.Drawing
    try {
        $img = [System.Drawing.Image]::FromFile($png)
        $dim = "$($img.Width)x$($img.Height)"
        $img.Dispose()
        Add-Result "PNG decodable" "$($info.monitors[0].width)x$($info.monitors[0].height)" $dim $true
    }
    catch {
        Add-Result "PNG decodable" "ok" "decode failed" $false
    }
    Write-Host "saved: $png"
}

# 5) stream -----------------------------------------------------------------
Write-Host ""
Write-Host "--- 5. GET /v1/stream.mjpg for ${Duration}s ---" -ForegroundColor Cyan
$streamFile = Join-Path $env:TEMP "sb_stream.bin"
$sw = [System.Diagnostics.Stopwatch]::StartNew()
& curl.exe -s -m $Duration -o $streamFile -H "Authorization: Bearer $token" "$base/v1/stream.mjpg?fps=30&quality=80" 2>$null
$sw.Stop()
if ((Test-Path $streamFile) -and (Get-Item $streamFile).Length -gt 0) {
    $len = (Get-Item $streamFile).Length
    $secs = [math]::Max($sw.Elapsed.TotalSeconds, 0.001)
    $mbps = [math]::Round(($len * 8) / $secs / 1MB, 2)
    Write-Host "bytes=$len duration=$([math]::Round($secs,2))s bitrate=$mbps Mbps"
    Add-Result "stream data" "> 50KB" "$([math]::Round($len/1KB)) KB" ($len -gt 50KB)
    Add-Result "stream bitrate" "recorded" "$mbps Mbps" $true
}
else {
    Add-Result "stream data" "> 50KB" "no output" $false
}
Remove-Item $streamFile -Force -ErrorAction SilentlyContinue

# report --------------------------------------------------------------------
Write-Host ""
Write-Host "================ REPORT ================" -ForegroundColor Yellow
$results | Format-Table -AutoSize Item, Expect, Actual, Pass | Out-String -Width 130 | Write-Host
$failed = ($results | Where-Object { -not $_.Pass }).Count
if ($failed -eq 0) {
    Write-Host "ALL PASS ($($results.Count) checks)" -ForegroundColor Green
    Write-Host "screenshot: $png"
    exit 0
}
Write-Host "$failed / $($results.Count) FAILED" -ForegroundColor Red
exit 2
