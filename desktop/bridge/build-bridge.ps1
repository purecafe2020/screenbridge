# Build the Java ADB bridge used by the Windows desktop build.
#
# Why Java instead of C++: Kadb has a JVM target, so the whole ADB protocol
# layer is reused. Flutter talks to this bridge over localhost HTTP.
#
# Requires: JDK 17+ on PATH (java, javac). No Gradle needed.
# Pinned to kadb-jvm 1.3.0: 2.1.x JVM jars are compiled for Java 21 (class 65)
# and cannot be read by JDK 17.
# ASCII only: Windows PowerShell 5.1 reads .ps1 as ANSI without a BOM.

param([switch]$SkipDownload)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$libs = Join-Path $root "libs"
$out = Join-Path $root "out"
New-Item -ItemType Directory -Force -Path $libs, $out | Out-Null

$jars = @(
    @{ n = "kadb-jvm-1.3.0.jar";                    u = "https://repo.maven.apache.org/maven2/com/flyfishxu/kadb-jvm/1.3.0/kadb-jvm-1.3.0.jar" },
    @{ n = "okio-jvm-3.16.4.jar";                    u = "https://repo.maven.apache.org/maven2/com/squareup/okio/okio-jvm/3.16.4/okio-jvm-3.16.4.jar" },
    @{ n = "kotlin-stdlib-2.2.21.jar";               u = "https://repo.maven.apache.org/maven2/org/jetbrains/kotlin/kotlin-stdlib/2.2.21/kotlin-stdlib-2.2.21.jar" },
    @{ n = "kotlinx-coroutines-core-jvm-1.10.2.jar"; u = "https://repo.maven.apache.org/maven2/org/jetbrains/kotlinx/kotlinx-coroutines-core-jvm/1.10.2/kotlinx-coroutines-core-jvm-1.10.2.jar" },
    @{ n = "bcprov-jdk15on-1.68.jar";                 u = "https://repo.maven.apache.org/maven2/org/bouncycastle/bcprov-jdk15on/1.68/bcprov-jdk15on-1.68.jar" },
    @{ n = "bcpkix-jdk15on-1.68.jar";                 u = "https://repo.maven.apache.org/maven2/org/bouncycastle/bcpkix-jdk15on/1.68/bcpkix-jdk15on-1.68.jar" },
    @{ n = "jmdns-3.6.2.jar";                        u = "https://repo.maven.apache.org/maven2/org/jmdns/jmdns/3.6.2/jmdns-3.6.2.jar" },
    @{ n = "spake2-java-1.0.5.jar";                  u = "https://jitpack.io/com/github/Flyfish233/spake2-java/1.0.5/spake2-java-1.0.5.jar" }
)

if (-not $SkipDownload) {
    # Clear old versions so incompatible class files never sit on the classpath.
    Get-ChildItem $libs -Filter "*.jar" -ErrorAction SilentlyContinue | Remove-Item -Force
    Get-ChildItem $out -Filter "*.jar" -ErrorAction SilentlyContinue | Remove-Item -Force

    foreach ($j in $jars) {
        $dest = Join-Path $libs $j.n
        Write-Host ("download " + $j.n)
        $ok = $false
        for ($attempt = 1; $attempt -le 5 -and -not $ok; $attempt++) {
            curl.exe -sS -L --ssl-no-revoke --max-time 90 -o $dest $j.u 2>$null
            if ((Test-Path $dest) -and ((Get-Item $dest).Length -gt 1000)) {
                $ok = $true
            } else {
                Write-Host ("  retry " + $attempt) -ForegroundColor Yellow
                Start-Sleep -Milliseconds 900
            }
        }
        if (-not $ok) { throw ("download failed: " + $j.n) }
    }
}

$cp = Join-Path $libs "*"
$src = Join-Path $root "src\io\screenbridge\bridge\SbBridge.java"

# Kadb JVM jars are Java 21 bytecode. Prefer the portable JDK 21 kept in the
# workspace; fall back to whatever javac is on PATH (must be 21+).
$javac = "javac"
$portable = Get-ChildItem "C:\Users\jlcgg\Documents\Loomy Workspace\.jdk21" -Recurse -Filter "javac.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
if ($portable) { $javac = $portable.FullName }
Write-Host ("javac: " + $javac)

Write-Host "=== javac ==="
& $javac -encoding UTF-8 -cp $cp -d $out $src
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

# Only copy jars needed for connect/shell/capture. BouncyCastle and spake2 are
# pairing-only and their version layout conflicts with the pinned spake2 1.0.5;
# desktop pairing is out of scope for this slice.
$needed = @(
    "kadb-jvm-1.3.0.jar",
    "okio-jvm-3.16.4.jar",
    "kotlin-stdlib-2.2.21.jar",
    "kotlinx-coroutines-core-jvm-1.10.2.jar",
    "jmdns-3.6.2.jar",
    "bcprov-jdk15on-1.68.jar",
    "bcpkix-jdk15on-1.68.jar"
)
Get-ChildItem $out -Filter "*.jar" -ErrorAction SilentlyContinue | Remove-Item -Force
foreach ($n in $needed) {
    Copy-Item (Join-Path $libs $n) $out -Force
}
Write-Host ("OK. classpath: " + $out)
