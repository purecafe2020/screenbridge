# 精简预编译 libtorrent（Windows x64 静态库）供 sb_torrent 桥链接。
# 与 Android 同一精简配置：MinSizeRel、关 OpenSSL/WebTorrent/i2p/
# logging/mutable-torrents/deprecated-functions/协议加密。
$ErrorActionPreference = 'Stop'

$LibtorrentVersion = if ($env:LIBTORRENT_VERSION) { $env:LIBTORRENT_VERSION } else { '2.0.11' }
$BoostVersion = if ($env:BOOST_VERSION) { $env:BOOST_VERSION } else { '1.86.0' }
$BoostVersionU = $BoostVersion -replace '\.', '_'
$Prefix = $env:SB_LIBTORRENT_PREFIX
if (-not $Prefix) { throw 'SB_LIBTORRENT_PREFIX required' }
$Work = if ($env:SB_LIBTORRENT_WORK) { $env:SB_LIBTORRENT_WORK } else { "$env:RUNNER_TEMP\sb-libtorrent" }
New-Item -ItemType Directory -Force -Path $Work, "$Prefix\include", "$Prefix\lib" | Out-Null

if (Test-Path "$Prefix\lib\torrent-rasterbar.lib") {
  Write-Host "libtorrent cache hit: $Prefix"
  Get-ChildItem "$Prefix\lib"
  exit 0
}

Set-Location $Work
if (-not (Test-Path "$Prefix\include\boost")) {
  Invoke-WebRequest -Uri "https://archives.boost.io/release/$BoostVersion/source/boost_$BoostVersionU.tar.gz" -OutFile boost.tar.gz
  tar xzf boost.tar.gz "boost_$BoostVersionU/boost"
  Copy-Item "boost_$BoostVersionU\boost" "$Prefix\include\boost" -Recurse
}

if (-not (Test-Path "libtorrent-$LibtorrentVersion")) {
  Invoke-WebRequest -Uri "https://github.com/arvidn/libtorrent/releases/download/v$LibtorrentVersion/libtorrent-rasterbar-$LibtorrentVersion.tar.gz" -OutFile libtorrent.tar.gz
  tar xzf libtorrent.tar.gz
}

cmake -S "libtorrent-$LibtorrentVersion" -B build-windows -A x64 `
  -DCMAKE_BUILD_TYPE=MinSizeRel `
  -DCMAKE_INSTALL_PREFIX="$Prefix" `
  -DBOOST_ROOT="$Prefix" `
  -DBoost_INCLUDE_DIR="$Prefix\include" `
  -DCMAKE_DISABLE_FIND_PACKAGE_OpenSSL=ON `
  -Dbuild_shared_libs=OFF `
  -Dbuild_tests=OFF -Dbuild_examples=OFF -Dbuild_tools=OFF `
  -Ddeprecated-functions=OFF `
  -Dencryption=OFF `
  -Di2p=OFF `
  -Dlogging=OFF `
  -Dmutable-torrents=OFF `
  -Dstreaming=ON `
  -Ddht=ON
if ($LASTEXITCODE -ne 0) { throw 'libtorrent cmake configure failed' }
cmake --build build-windows --config MinSizeRel --parallel
if ($LASTEXITCODE -ne 0) { throw 'libtorrent build failed' }
cmake --install build-windows --config MinSizeRel
Get-ChildItem "$Prefix\lib"
