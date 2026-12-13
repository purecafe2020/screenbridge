# 精简预编译 libtorrent（Windows x64 静态库）供 sb_torrent 桥链接。
$ErrorActionPreference = 'Stop'
Set-PSDebug -Trace 1

$LibtorrentVersion = if ($env:LIBTORRENT_VERSION) { $env:LIBTORRENT_VERSION } else { '2.0.11' }
$BoostVersion = if ($env:BOOST_VERSION) { $env:BOOST_VERSION } else { '1.86.0' }
$BoostVersionU = $BoostVersion -replace '\.', '_'
$Prefix = $env:SB_LIBTORRENT_PREFIX
if (-not $Prefix) { throw 'SB_LIBTORRENT_PREFIX required' }
$Work = if ($env:SB_LIBTORRENT_WORK) { $env:SB_LIBTORRENT_WORK } else { "$env:RUNNER_TEMP\sb-libtorrent" }
New-Item -ItemType Directory -Force -Path $Work, "$Prefix\include", "$Prefix\lib" | Out-Null
cmake --version
Write-Host "Prefix=$Prefix Work=$Work"

if (Test-Path "$Prefix\lib\torrent-rasterbar.lib") {
  Write-Host "libtorrent cache hit: $Prefix"; Get-ChildItem "$Prefix\lib"; exit 0
}

function Fetch($Url, $Out) {
  for ($i = 1; $i -le 3; $i++) {
    try {
      Invoke-WebRequest -Uri $Url -OutFile $Out -UseBasicParsing
      Get-Item $Out | Select-Object Name, Length; return
    } catch {
      Write-Host "download failed attempt $i : $Url : $_"; Start-Sleep 5
    }
  }
  throw "download failed after 3 attempts: $Url"
}

Set-Location $Work
if (-not (Test-Path "$Prefix\include\boost")) {
  Fetch "https://archives.boost.io/release/$BoostVersion/source/boost_$BoostVersionU.tar.gz" boost.tar.gz
  tar xzf boost.tar.gz "boost_$BoostVersionU/boost"
  if ($LASTEXITCODE -ne 0) { throw 'boost extract failed' }
  Copy-Item "boost_$BoostVersionU\boost" "$Prefix\include\boost" -Recurse
}
# Boost 头文件版无 BoostConfig.cmake；CMake 4 已移除 FindBoost，自备最小 config。
$BoostCmakeDir = "$Prefix\lib\cmake\Boost-$BoostVersion"
New-Item -ItemType Directory -Force -Path $BoostCmakeDir | Out-Null
$PrefixFwd = $Prefix -replace '\\', '/'
@"
set(Boost_FOUND TRUE)
set(Boost_VERSION "$BoostVersion")
set(Boost_INCLUDE_DIRS "$PrefixFwd/include")
if(NOT TARGET Boost::headers)
  add_library(Boost::headers INTERFACE IMPORTED)
  set_target_properties(Boost::headers PROPERTIES
    INTERFACE_INCLUDE_DIRECTORIES "$PrefixFwd/include")
endif()
if(NOT TARGET Boost::boost)
  add_library(Boost::boost INTERFACE IMPORTED)
  set_target_properties(Boost::boost PROPERTIES
    INTERFACE_INCLUDE_DIRECTORIES "$PrefixFwd/include")
endif()
"@ | Set-Content "$BoostCmakeDir\BoostConfig.cmake" -Encoding ascii
@"
set(PACKAGE_VERSION "$BoostVersion")
if(PACKAGE_VERSION VERSION_LESS PACKAGE_FIND_VERSION)
  set(PACKAGE_VERSION_COMPATIBLE FALSE)
else()
  set(PACKAGE_VERSION_COMPATIBLE TRUE)
endif()
"@ | Set-Content "$BoostCmakeDir\BoostConfigVersion.cmake" -Encoding ascii

# 发布包解压目录名是 libtorrent-rasterbar-<ver>
$Src = $null
foreach ($d in @("libtorrent-rasterbar-$LibtorrentVersion", "libtorrent-$LibtorrentVersion")) {
  if (Test-Path $d) { $Src = $d; break }
}
if (-not $Src) {
  Fetch "https://github.com/arvidn/libtorrent/releases/download/v$LibtorrentVersion/libtorrent-rasterbar-$LibtorrentVersion.tar.gz" libtorrent.tar.gz
  tar tzf libtorrent.tar.gz | Select-Object -First 5
  tar xzf libtorrent.tar.gz
  if ($LASTEXITCODE -ne 0) { throw 'libtorrent extract failed' }
  foreach ($d in @("libtorrent-rasterbar-$LibtorrentVersion", "libtorrent-$LibtorrentVersion")) {
    if (Test-Path $d) { $Src = $d; break }
  }
}
Write-Host "libtorrent source dir: $Src"
if (-not $Src) { Get-ChildItem; throw 'libtorrent source dir not found after extract' }
Get-ChildItem "$Src\deps" -ErrorAction SilentlyContinue

if (Test-Path build-windows) { Remove-Item build-windows -Recurse -Force }
cmake -S $Src -B build-windows -A x64 `
  -DCMAKE_BUILD_TYPE=MinSizeRel `
  -DCMAKE_INSTALL_PREFIX="$Prefix" `
  -DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreadedDLL `
  -DBoost_DIR="$BoostCmakeDir" `
  -DCMAKE_DISABLE_FIND_PACKAGE_OpenSSL=ON `
  -DBUILD_SHARED_LIBS=OFF `
  -Dbuild_tests=OFF -Dbuild_examples=OFF -Dbuild_tools=OFF `
  -Ddeprecated-functions=OFF `
  -Dencryption=OFF `
  -Di2p=OFF `
  -Dlogging=OFF `
  -Dmutable-torrents=OFF `
  -Dstreaming=ON `
  -Ddht=ON
if ($LASTEXITCODE -ne 0) { throw 'libtorrent cmake configure failed' }
cmake --build build-windows --config MinSizeRel --parallel --verbose
if ($LASTEXITCODE -ne 0) { throw 'libtorrent build failed' }
cmake --install build-windows --config MinSizeRel
if ($LASTEXITCODE -ne 0) { throw 'libtorrent install failed' }
Get-ChildItem "$Prefix\lib" -Recurse | Select-Object FullName, Length
if (-not (Test-Path "$Prefix\lib\torrent-rasterbar.lib")) {
  throw 'torrent-rasterbar.lib missing after install (see listing above)'
}
