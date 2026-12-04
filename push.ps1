param(
    [Parameter(Mandatory = $true)][string]$Message
)

# ASCII only: Windows PowerShell 5.1 reads .ps1 as ANSI without a BOM.
$ErrorActionPreference = "Stop"

$repo = "C:\Users\jlcgg\Documents\Loomy Workspace\ScreenBridge"
$key = "C:\Users\jlcgg\Documents\Loomy Workspace\.screenbridge-ssh\id_ed25519"

if (-not (Test-Path $key)) {
    Write-Host "SSH key not found: $key" -ForegroundColor Red
    exit 1
}

$env:GIT_SSH_COMMAND = "ssh -i `"$key`" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20"

Set-Location $repo

Write-Host "=== git add ===" -ForegroundColor Cyan
git add -A
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Write-Host "=== git commit ===" -ForegroundColor Cyan
git -c core.autocrlf=false -c user.name="purecafe2020" -c user.email="48848280+purecafe2020@users.noreply.github.com" commit -m $Message
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Write-Host "=== git push ===" -ForegroundColor Cyan
git push origin main
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Write-Host "DONE. Branch: " -NoNewline
git log --oneline -1
