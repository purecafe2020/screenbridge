# ScreenBridge self-hosted parser backend - Windows one-click deploy.
# Usage: right-click this file -> Run with PowerShell, or in this folder:
#   powershell -ExecutionPolicy Bypass -File .\deploy-windows.ps1
# Messages are in English on purpose (PowerShell 5.1 garbles non-ASCII in .ps1).

$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

function Fail($msg) {
    Write-Host ""
    Write-Host "[FAILED] $msg" -ForegroundColor Red
    Read-Host "Press Enter to exit"
    exit 1
}

Write-Host "== ScreenBridge parser backend deploy =="

# 1) Docker must be installed and running.
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Fail "Docker not found. Install Docker Desktop from https://www.docker.com/products/docker-desktop/ , start it, wait until it shows 'Engine running', then run this script again."
}
docker version | Out-Null
if ($LASTEXITCODE -ne 0) {
    Fail "Docker is installed but the engine is not running. Start Docker Desktop, wait until it shows 'Engine running', then run this script again."
}
Write-Host "[OK] Docker is running."

# 2) Runtime folders.
New-Item -ItemType Directory -Force -Path .\config, .\openlist-data | Out-Null

# 3) Douyin engine config: extract the default from the image once.
#    (docker cp avoids PowerShell text-encoding corruption of the YAML.)
if (-not (Test-Path .\douyin-web.yaml)) {
    Write-Host "First run: pulling the Douyin engine image and extracting its default config..."
    docker pull evil0ctal/douyin_tiktok_download_api:V4.1.2 | Out-Null
    $cid = docker create evil0ctal/douyin_tiktok_download_api:V4.1.2
    docker cp "${cid}:/app/crawlers/douyin/web/config.yaml" .\douyin-web.yaml
    docker rm $cid | Out-Null
    Write-Host "[OK] douyin-web.yaml created."
    Write-Host "     NOTE: Douyin parsing needs YOUR OWN Douyin cookie inside douyin-web.yaml"
    Write-Host "     (see README.md). Without it Douyin may fail and fall back to yt-dlp;"
    Write-Host "     all other platforms work right away. You can edit it later and rerun."
}

# 4) Build and start the whole stack.
docker compose up -d --build
if ($LASTEXITCODE -ne 0) {
    Fail "docker compose up failed. Run 'docker compose logs' in this folder and send the output back."
}

# 5) Wait for the gateway health endpoint.
Write-Host "Waiting for the gateway to become healthy..."
$ok = $false
for ($i = 0; $i -lt 30; $i++) {
    try {
        $r = Invoke-RestMethod -Uri http://localhost:8080/health -TimeoutSec 3
        $ok = $true
        break
    } catch {
        Start-Sleep -Seconds 2
    }
}
if (-not $ok) {
    Fail "Gateway did not become healthy within 60s. Run 'docker compose logs gateway' and send the output back."
}
Write-Host "[OK] Gateway healthy: $($r | ConvertTo-Json -Compress)"

# 6) Tell the user exactly what to type into the app.
$ips = Get-NetIPAddress -AddressFamily IPv4 |
    Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
    Select-Object -ExpandProperty IPAddress
Write-Host ""
Write-Host "================ Fill this in the app ================"
foreach ($ip in $ips) {
    Write-Host "  Settings -> Parse service :  http://${ip}:8080"
}
Write-Host "  OpenList (cloud drives)   :  http://<the same IP>:5244"
Write-Host "======================================================"
Write-Host "Phone and PC must be on the same Wi-Fi / LAN."
Write-Host "If the phone cannot connect, allow Docker Desktop through Windows Firewall."
Write-Host "Stop everything later with:  docker compose down"
Read-Host "Press Enter to exit"
