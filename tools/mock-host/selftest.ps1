# ScreenBridge mock-host self-test
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File selftest.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File selftest.ps1 -Width 1920 -Height 1080 -Duration 6
#
# Starts mock-host, runs every M0 validation point of Protocol v1, prints a report.
# Re-run this after any protocol change. Keep this file ASCII-only:
# Windows PowerShell 5.1 reads .ps1 as ANSI unless it has a BOM, which garbles CJK text.

param(
    [string]$Pin = "123456",
    [int]$Width = 1280,
    [int]$Height = 720,
    [int]$Fps = 30,
    [int]$Duration = 4,
    [int]$Port = 8710
)

$ErrorActionPreference = "Continue"
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $root
$base = "http://127.0.0.1:$Port"

function Write-Section($t) { Write-Host ""; Write-Host "--- $t ---" -ForegroundColor Cyan }

Write-Host "starting mock-host ..." -ForegroundColor Yellow
$outLog = Join-Path $root "selftest.out.log"
$errLog = Join-Path $root "selftest.err.log"
$proc = Start-Process dart `
    -ArgumentList "run", "bin/mock_host.dart", "--pin", $Pin, "--width", $Width, "--height", $Height, "--fps", $Fps, "--port", $Port `
    -WorkingDirectory $root `
    -RedirectStandardOutput $outLog `
    -RedirectStandardError $errLog `
    -PassThru

# Poll until ready: `dart run` compiles on first launch, a fixed sleep gives false failures.
$ready = $false
for ($i = 0; $i -lt 80; $i++) {
    Start-Sleep -Milliseconds 500
    if ($proc.HasExited) { break }
    $code = & curl.exe -s -o NUL -w "%{http_code}" --max-time 2 "$base/v1/info" 2>$null
    if ($code -eq "200") { $ready = $true; break }
}
if (-not $ready) {
    Write-Host "FAILED to start mock-host" -ForegroundColor Red
    Get-Content $errLog -ErrorAction SilentlyContinue
    Get-Content $outLog -ErrorAction SilentlyContinue
    if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }
    exit 1
}

$results = @()

try {
    # 1 ---------------------------------------------------------------------
    Write-Section "1. GET /v1/info"
    $infoRaw = & curl.exe -s --max-time 5 "$base/v1/info"
    Write-Host $infoRaw
    $info = $infoRaw | ConvertFrom-Json
    $results += [pscustomobject]@{ Item = "info.protocol"; Expect = "1"; Actual = "$($info.protocol)"; Pass = ($info.protocol -eq 1) }
    $results += [pscustomobject]@{ Item = "info.monitors"; Expect = ">=1"; Actual = "$($info.monitors.Count)"; Pass = ($info.monitors.Count -ge 1) }

    # 2 ---------------------------------------------------------------------
    Write-Section "2. unauth frame request (expect 401)"
    $code = & curl.exe -s -o NUL -w "%{http_code}" --max-time 5 "$base/v1/frame"
    Write-Host "HTTP=$code"
    $results += [pscustomobject]@{ Item = "frame without token"; Expect = "401"; Actual = $code; Pass = ($code -eq "401") }

    # 3 ---------------------------------------------------------------------
    Write-Section "3. wrong PIN (expect 401 PIN_MISMATCH)"
    $badBody = Join-Path $root "_selftest_bad.json"
    '{"pin":"999999"}' | Set-Content -Path $badBody -Encoding ASCII
    $bad = & curl.exe -s -w " HTTP=%{http_code}" --max-time 5 -X POST -H "Content-Type: application/json" --data-binary "@$badBody" "$base/v1/pair"
    Write-Host $bad
    $results += [pscustomobject]@{ Item = "wrong PIN rejected"; Expect = "PIN_MISMATCH"; Actual = $(if ($bad -match "PIN_MISMATCH") { "PIN_MISMATCH" } else { "?" }); Pass = ($bad -match "PIN_MISMATCH") }

    # 4 ---------------------------------------------------------------------
    Write-Section "4. correct PIN pairing"
    $okBody = Join-Path $root "_selftest_ok.json"
    "{""pin"":""$Pin"",""client"":{""name"":""selftest""}}" | Set-Content -Path $okBody -Encoding ASCII
    $pairRaw = & curl.exe -s --max-time 5 -X POST -H "Content-Type: application/json" --data-binary "@$okBody" "$base/v1/pair"
    Write-Host $pairRaw
    $pair = $pairRaw | ConvertFrom-Json
    $token = $pair.token
    $results += [pscustomobject]@{ Item = "pair returns token"; Expect = "64 hex"; Actual = "$($token.Length) chars"; Pass = ($token.Length -eq 64) }

    # 5 ---------------------------------------------------------------------
    Write-Section "5. single frame + latency"
    $hdrFile = Join-Path $root "selftest_headers.txt"
    $pngFile = Join-Path $root "selftest_frame.png"
    $t1 = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $stat = & curl.exe -s --max-time 10 -D $hdrFile -o $pngFile -w "%{http_code}|%{size_download}|%{time_total}" -H "Authorization: Bearer $token" "$base/v1/frame?format=png"
    $t2 = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $parts = $stat.ToString().Split('|')
    $tsLine = (Get-Content $hdrFile | Select-String "X-SB-Ts:").ToString()
    $ts = [int64]($tsLine -replace "[^0-9]", "")
    $e2e = $t2 - $ts
    Write-Host "http=$($parts[0]) bytes=$($parts[1]) time_total=$($parts[2])s e2e=$e2e ms"
    $results += [pscustomobject]@{ Item = "frame HTTP"; Expect = "200"; Actual = $parts[0]; Pass = ($parts[0] -eq "200") }
    $results += [pscustomobject]@{ Item = "frame size"; Expect = "< 3MB"; Actual = "$([math]::Round([int64]$parts[1]/1KB)) KB"; Pass = ([int64]$parts[1] -lt 3MB) }
    $results += [pscustomobject]@{ Item = "e2e latency (loopback)"; Expect = "< 300ms"; Actual = "$e2e ms"; Pass = ($e2e -lt 300) }

    $bytes = [System.IO.File]::ReadAllBytes($pngFile)
    $magic = ($bytes[0..7] | ForEach-Object { $_.ToString('X2') }) -join ' '
    $results += [pscustomobject]@{ Item = "PNG signature"; Expect = "89 50 4E 47 0D 0A 1A 0A"; Actual = $magic; Pass = ($magic -eq "89 50 4E 47 0D 0A 1A 0A") }

    Add-Type -AssemblyName System.Drawing
    try {
        $img = [System.Drawing.Image]::FromFile($pngFile)
        $dim = "$($img.Width)x$($img.Height)"
        $img.Dispose()
        $results += [pscustomobject]@{ Item = "PNG decodable"; Expect = "$($Width)x$($Height)"; Actual = $dim; Pass = ($dim -eq "$($Width)x$($Height)") }
    }
    catch {
        $results += [pscustomobject]@{ Item = "PNG decodable"; Expect = "ok"; Actual = "decode failed"; Pass = $false }
    }

    # 6 ---------------------------------------------------------------------
    Write-Section "6. MJPEG stream for ${Duration}s"
    $streamFile = Join-Path $root "selftest_stream.bin"
    if (Test-Path $streamFile) { Remove-Item $streamFile -Force }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    & curl.exe -s --max-time $Duration -o $streamFile -H "Authorization: Bearer $token" "$base/v1/stream.mjpg?fps=$Fps" 2>$null
    $sw.Stop()
    if ((Test-Path $streamFile) -and (Get-Item $streamFile).Length -gt 0) {
        $len = (Get-Item $streamFile).Length
        $secs = [math]::Max($sw.Elapsed.TotalSeconds, 0.001)
        $mbps = [math]::Round(($len * 8) / $secs / 1MB, 2)
        Write-Host "bytes=$len duration=$([math]::Round($secs,2))s bitrate=$mbps Mbps"
        $results += [pscustomobject]@{ Item = "MJPEG received bytes"; Expect = "> 100KB"; Actual = "$([math]::Round($len/1KB)) KB"; Pass = ($len -gt 100KB) }
        $results += [pscustomobject]@{ Item = "MJPEG bitrate baseline"; Expect = "recorded"; Actual = "$mbps Mbps"; Pass = $true }
        $head = [System.IO.File]::ReadAllBytes($streamFile)
        $ascii = [System.Text.Encoding]::ASCII.GetString($head, 0, [math]::Min(200, $head.Length))
        $results += [pscustomobject]@{ Item = "MJPEG boundary"; Expect = "--sbframe"; Actual = $(if ($ascii.Contains("--sbframe")) { "--sbframe" } else { "missing" }); Pass = $ascii.Contains("--sbframe") }
    }
    else {
        $results += [pscustomobject]@{ Item = "MJPEG received bytes"; Expect = "> 100KB"; Actual = "no output"; Pass = $false }
    }

    # 7 ---------------------------------------------------------------------
    Write-Section "7. M2 reserved endpoint (expect 501)"
    $code = & curl.exe -s -o NUL -w "%{http_code}" --max-time 5 -X POST -H "Authorization: Bearer $token" "$base/v1/record/start"
    Write-Host "HTTP=$code"
    $results += [pscustomobject]@{ Item = "record/start not implemented"; Expect = "501"; Actual = $code; Pass = ($code -eq "501") }
}
finally {
    if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Milliseconds 500
}

Write-Host ""
Write-Host "================ M0 SELFTEST REPORT ================" -ForegroundColor Yellow
$results | Format-Table -AutoSize Item, Expect, Actual, Pass | Out-String -Width 130 | Write-Host
$failed = ($results | Where-Object { -not $_.Pass }).Count
if ($failed -eq 0) {
    Write-Host "ALL PASS ($($results.Count) checks)" -ForegroundColor Green
    exit 0
}
Write-Host "$failed / $($results.Count) FAILED" -ForegroundColor Red
exit 2
