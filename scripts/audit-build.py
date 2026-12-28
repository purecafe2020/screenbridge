#!/usr/bin/env python3
"""Build audit / preflight for ScreenBridge releases.

Why this exists: on 2026-12-13 the v0.23.0 release burned seven CI
round-trips on defects that were all visible in the source tree before
any build started (wrong extract-dir name, lowercase BUILD_SHARED_LIBS,
tar|head SIGPIPE under pipefail, find_library re-rooted by the Android
toolchain, NDK version drift between prebuild and gradle, '#' comments
in a Kotlin DSL file, abiFilters not cleared so gradle also built
armeabi-v7a against an arm64-only engine). Every check below encodes
one of those failure modes so it fails in seconds, locally or as the
first CI step, instead of after a 5-18 minute native build.

Usage:
    python3 scripts/audit-build.py        # from repo root, any cwd works

Stdlib only. Prints one PASS/FAIL line per check; exit 1 if any FAIL.
"""

import re
import sys
from pathlib import Path

# Windows CI consoles default to a legacy code page (cp1252); printing a
# check line containing CJK text then raises UnicodeEncodeError and kills
# the audit itself (v0.24.0 build-windows preflight). Force UTF-8 output
# with replacement so the audit can never crash on its own report.
for _stream in (sys.stdout, sys.stderr):
    try:
        _stream.reconfigure(encoding="utf-8", errors="replace")
    except (AttributeError, ValueError):
        pass

ROOT = Path(__file__).resolve().parent.parent

GRADLE = ROOT / "apps/mobile/android/app/build.gradle.kts"
WORKFLOW = ROOT / ".github/workflows/release.yml"
CMAKE = ROOT / "apps/mobile/native/sb_torrent/CMakeLists.txt"
BRIDGE_CPP = ROOT / "apps/mobile/native/sb_torrent/sb_torrent.cpp"
SCRIPT_SH = ROOT / "scripts/build-libtorrent-android.sh"
SCRIPT_PS1 = ROOT / "scripts/build-libtorrent-windows.ps1"
PUBSPEC = ROOT / "apps/mobile/pubspec.yaml"
STREAM_PLAYER = ROOT / "apps/mobile/lib/core/stream_player.dart"
MERGED_PLAYBACK = ROOT / "apps/mobile/lib/core/merged_playback.dart"
YOUTUBE_RESOLVER = ROOT / "apps/mobile/lib/core/youtube_resolver.dart"
PLAYBACK_PROBE = ROOT / "apps/mobile/lib/core/playback_probe.dart"
CHANGELOG = ROOT / "CHANGELOG.md"

results = []


def check(name, ok, detail=""):
    results.append((name, bool(ok), detail))
    mark = "PASS" if ok else "FAIL"
    line = f"[{mark}] {name}"
    if detail:
        line += f" — {detail}"
    print(line)


def read(path):
    return path.read_text(encoding="utf-8", errors="replace").replace("\r\n", "\n")


def strip_cpp_comments(text):
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    return re.sub(r"//[^\n]*", "", text)


# ---------------------------------------------------------------- gradle
def audit_gradle():
    text = read(GRADLE)

    hash_lines = [
        i + 1
        for i, ln in enumerate(text.splitlines())
        if ln.lstrip().startswith("#")
    ]
    check(
        "gradle: no '#' comments (Kotlin DSL needs //)",
        not hash_lines,
        f"lines {hash_lines}" if hash_lines else "",
    )

    m = re.search(r'ndkVersion\s*=\s*"([^"]+)"', text)
    gradle_ndk = m.group(1) if m else None
    check("gradle: ndkVersion pinned", gradle_ndk is not None, gradle_ndk or "missing")

    workflow = read(WORKFLOW)
    m = re.search(r'SB_NDK_VERSION:\s*"?([\d.]+)"?', workflow)
    yml_ndk = m.group(1) if m else None
    check(
        "ndk: release.yml SB_NDK_VERSION matches gradle ndkVersion",
        gradle_ndk is not None and yml_ndk == gradle_ndk,
        f"gradle={gradle_ndk} yml={yml_ndk}",
    )

    script = read(SCRIPT_SH)
    m = re.search(r'SB_NDK_VERSION:?-([\d.]+)\}', script) or re.search(
        r'SB_NDK_VERSION="\$\{SB_NDK_VERSION:-([\d.]+)\}"', script
    )
    sh_ndk = m.group(1) if m else None
    check(
        "ndk: build-libtorrent-android.sh default matches gradle ndkVersion",
        gradle_ndk is not None and sh_ndk == gradle_ndk,
        f"gradle={gradle_ndk} script={sh_ndk}",
    )

    clear_at = text.find("abiFilters.clear()")
    add_at = text.find('abiFilters += "arm64-v8a"')
    other_abis = re.findall(r'abiFilters \+= "([^"]+)"', text)
    check(
        "gradle: abiFilters cleared, then arm64-v8a only",
        0 <= clear_at < add_at and other_abis == ["arm64-v8a"],
        f"filters={other_abis}",
    )
    return gradle_ndk


# -------------------------------------------------------------- workflow
def audit_workflow(gradle_ndk):
    text = read(WORKFLOW)

    # YAML sanity without pyyaml: no tabs, balanced job/step structure,
    # and use pyyaml for a real parse when it happens to be installed.
    tab_lines = [i + 1 for i, ln in enumerate(text.splitlines()) if "\t" in ln]
    yaml_ok = not tab_lines and "jobs:" in text
    yaml_detail = f"tab chars on lines {tab_lines}" if tab_lines else "structural"
    try:
        import yaml  # type: ignore

        yaml.safe_load(text)
        yaml_detail = "pyyaml parse ok"
    except ImportError:
        pass
    except Exception as exc:  # yaml present but file broken
        yaml_ok = False
        yaml_detail = f"pyyaml: {exc}"
    check("release.yml: YAML parses / no tabs", yaml_ok, yaml_detail)

    check(
        "release.yml: flutter build apk pins --target-platform android-arm64",
        bool(re.search(r"flutter build apk[^\n]*--target-platform android-arm64", text)),
    )

    cache_keys = re.findall(r"^\s*key:\s*(\S+)", text, flags=re.M)
    android_keys = [k for k in cache_keys if "android" in k]
    check(
        "release.yml: Android libtorrent cache key contains NDK version",
        bool(android_keys)
        and gradle_ndk is not None
        and all(gradle_ndk in k for k in android_keys),
        f"keys={android_keys}",
    )

    # Android build step must tee its log and emit ::error:: annotations
    # (visible on the public run page) so failures are diagnosable
    # without asking anyone for screenshots.
    step = re.search(
        r"- name: Build Android APK\n(.*?)(?=\n      - name: |\Z)", text, flags=re.S
    )
    step_text = step.group(1) if step else ""
    check(
        "release.yml: Android build step has tee + grep + ::error:: diagnostics",
        "tee" in step_text and "grep" in step_text and "::error::" in step_text,
    )
    # Regression (v0.24.2): Android job failed in Gradle with zero
    # Android/native/pubspec changes vs the green v0.24.1 (transient
    # Maven/network class), and the old one-line grep only surfaced
    # "FAILURE: Build failed" — the real cause after "What went wrong:"
    # never reached the public annotations. Keep the cause-block
    # extraction and the one-shot transient retry.
    check(
        "release.yml: Android failure emits What-went-wrong block + transient retry",
        "What went wrong" in step_text
        and "Could not resolve" in step_text
        and "retrying once" in step_text,
    )

    # The audit itself must run fail-fast in both jobs: exactly
    # one audit step per job (count exact, not at-least).
    audit_steps = text.count("- name: Build audit (preflight)")
    audit_runs = len(re.findall(r"run: python3? scripts/audit-build\.py", text))
    check(
        "release.yml: audit-build.py wired into both jobs (exact count)",
        audit_steps == 2 and audit_runs == 2,
        f"steps={audit_steps} runs={audit_runs}",
    )

    # Flutter version parity: Windows manual zip vs Android
    # flutter-action pin must be the same version.
    win_flutter = re.search(r"flutter_windows_([\d.]+)-stable\.zip", text)
    android_flutter = re.search(r"flutter-version:\s*'([\d.]+)'", text)
    check(
        "release.yml: flutter version parity windows/android",
        win_flutter is not None
        and android_flutter is not None
        and win_flutter.group(1) == android_flutter.group(1),
        f"win={win_flutter.group(1) if win_flutter else None} "
        f"android={android_flutter.group(1) if android_flutter else None}",
    )

    # Semver tag validation + stamp verification in both jobs.
    check(
        "release.yml: semver tag validation in both jobs",
        text.count("- name: Validate semver tag") == 2
        and "is not semver vX.Y.Z" in text,
    )
    check(
        "release.yml: stamp verification grep in both jobs",
        text.count("stamp verification failed: pubspec.yaml") == 2
        and text.count("stamp verification failed: version.dart") == 2,
    )

    # Artifact hard gates: cacert / libmpv / exe must ship.
    check(
        "release.yml: Windows bundle fails if exe/cacert/libmpv missing",
        "::error::exe missing from Windows bundle" in text
        and "::error::cacert.pem missing from Windows bundle" in text
        and "::error::libmpv dll missing from Windows bundle" in text,
    )
    check(
        "release.yml: APK fails if cacert/libmpv missing",
        "::error::cacert.pem missing from APK" in text
        and "::error::libmpv.so missing from APK" in text,
    )

    # Magnet engine must be in the shipped artifact, not just built:
    # v0.23.4 Windows zip shipped without sb_torrent.dll (install rule
    # captured the default CMAKE_INSTALL_PREFIX) and CI only warned.
    check(
        "release.yml: Windows bundle fails build if sb_torrent.dll missing",
        "::error::sb_torrent.dll missing" in text,
    )
    check(
        "release.yml: APK fails build if libsb_torrent.so missing",
        "::error::libsb_torrent.so missing" in text,
    )
    check(
        "release.yml: no misleading 'Windows稍后附上' release text",
        "随后附上" not in text and "稍后附上" not in text,
    )
    # Regression (v0.24.0): this audit crashed on Windows CI printing the
    # CJK check name above under a cp1252 console. The stdout/stderr
    # UTF-8 reconfigure guard at module top must stay.
    self_text = read(Path(__file__).resolve())
    check(
        "audit-build.py: stdout/stderr UTF-8 reconfigure guard (Windows cp1252)",
        'reconfigure(encoding="utf-8", errors="replace")' in self_text,
    )
    win_cmake = read(ROOT / "apps/mobile/windows/CMakeLists.txt")
    check(
        "windows/CMakeLists: sb_torrent installs to INSTALL_BUNDLE_LIB_DIR (exe dir)",
        bool(re.search(
            r"install\(TARGETS sb_torrent.*?INSTALL_BUNDLE_LIB_DIR",
            win_cmake, flags=re.S,
        ))
        and 'install(TARGETS sb_torrent RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}"'
        not in win_cmake,
    )


# ---------------------------------------------------------------- native
DEPRECATED_FIELDS = [
    "seeding_time",
    "active_time",
    "finished_time",
    "time_since_upload",
    "time_since_download",
    "time_since_dht_announce",
    "last_scrape",
    "announce_interval",
    "need_save_resume",
    "upload_mode",
    "share_mode",
    "super_seeding",
    "seed_mode",
    "queued_for_checking",
    "allocating",
]


def audit_native():
    cmake = read(CMAKE)
    cmake_code = "\n".join(
        ln for ln in cmake.splitlines() if not ln.lstrip().startswith("#")
    )
    check(
        "CMakeLists: no find_library (Android find-root re-roots absolute paths)",
        "find_library" not in cmake_code,
    )

    cpp = strip_cpp_comments(read(BRIDGE_CPP))
    hits = [
        f
        for f in DEPRECATED_FIELDS
        if re.search(r"(?:\.|->)\s*" + f + r"\b", cpp)
    ]
    check(
        "sb_torrent.cpp: no deprecated torrent_status fields (deprecated-functions=OFF)",
        not hits,
        f"found={hits}" if hits else "",
    )

    # snprintf sanity: for each call, count %-specifiers in the format
    # string literal(s) and compare with the number of trailing args.
    # %% is an escaped percent, not a specifier. This is a heuristic
    # (args split on top-level commas), enough to catch the arg-count
    # misalignment that produced MSVC C4473/C4477 cascades.
    problems = []
    for m in re.finditer(r"std::snprintf\s*\(", cpp):
        start = m.end()
        depth, i, in_str, esc = 1, start, False, False
        while i < len(cpp) and depth:
            ch = cpp[i]
            if in_str:
                if esc:
                    esc = False
                elif ch == "\\":
                    esc = True
                elif ch == '"':
                    in_str = False
            elif ch == '"':
                in_str = True
            elif ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
            i += 1
        call = cpp[start : i - 1]
        # Split top-level commas (outside strings/parens).
        parts, buf, depth, in_str, esc = [], "", 0, False, False
        for ch in call:
            if in_str:
                buf += ch
                if esc:
                    esc = False
                elif ch == "\\":
                    esc = True
                elif ch == '"':
                    in_str = False
            elif ch == '"':
                in_str = True
                buf += ch
            elif ch in "([":
                depth += 1
                buf += ch
            elif ch in ")]":
                depth -= 1
                buf += ch
            elif ch == "," and depth == 0:
                parts.append(buf)
                buf = ""
            else:
                buf += ch
        if buf.strip():
            parts.append(buf)
        if len(parts) < 3:
            continue
        fmt = "".join(re.findall(r'"((?:[^"\\]|\\.)*)"', parts[2]))
        specs = len(re.findall(r"%(?!%)[-+ 0#]*\d*(?:\.\d+)?(?:hh|h|ll|l|z|j|t|L)?[diouxXeEfFgGaAcspn]", fmt))
        args = len(parts) - 3
        if specs != args:
            line = cpp[: m.start()].count("\n") + 1
            problems.append(f"line {line}: {specs} specifiers vs {args} args")
    check(
        "sb_torrent.cpp: snprintf format/arg counts match",
        not problems,
        "; ".join(problems),
    )


# --------------------------------------------------------------- scripts
def audit_scripts():
    for path, label in [(SCRIPT_SH, "android.sh"), (SCRIPT_PS1, "windows.ps1")]:
        text = read(path)
        code = "\n".join(
            ln for ln in text.splitlines() if not ln.lstrip().startswith("#")
        )
        check(
            f"{label}: no 'tar tzf | head' pipefail trap",
            not re.search(r"tar\s+tzf[^\n]*\|\s*head", code),
        )
        check(
            f"{label}: BUILD_SHARED_LIBS uppercase (lowercase is silently ignored)",
            "BUILD_SHARED_LIBS=OFF" in code and "build_shared_libs" not in code,
        )
        check(
            f"{label}: extract dir is libtorrent-rasterbar-<ver>",
            "libtorrent-rasterbar-" in code,
        )



# ------------------------------------------------------------ stream player
def audit_stream_player():
    text = read(STREAM_PLAYER)
    # 2026-12-13 Windows 真机：X twimg 清单被 mpv 以 unsafe URL
    # 拒绝、YouTube 清单因 cache-on-disk 无可写 cache-dir 报
    # Failed to create file cache 后 avformat_open 失败。
    check(
        "stream_player: load-unsafe-playlists set for http(s) streams",
        "'load-unsafe-playlists'" in text
        and "playbackPlaylistProperties" in text,
    )
    check(
        "stream_player: cache-dir under app support, disk cache gated on it",
        "AppData.support()" in text
        and "'cache-dir'" in text
        and "'cache-on-disk': 'no'" in text
        and "playbackCacheProperties" in text,
    )
    check(
        "stream_player: forced hls demuxer covers manifest + external audio",
        "needsForcedHlsDemuxer" in text
        and "manifest.googlevideo.com" in text
        and "audioUrl" in text.split("playbackDemuxerProperties", 1)[-1],
    )
    check(
        "stream_player: never empty-string reset of demuxer-lavf-format",
        "'demuxer-lavf-format': ''" not in text
        and "'reset-on-next-file': 'demuxer-lavf-format'" in text,
    )
    # 空串复位白名单：只有 referrer/http-proxy/audio-files 允许写空串
    # （mpv 语义=无 referrer/无代理，已真机验证）；其余属性
    # 空串复位一律禁止（demuxer-lavf-format 空串曾致全挂）。
    empty_resets = set(re.findall(r"'([a-z0-9-]+)':\s*(?:proxy \?\? )?''", text))
    empty_resets |= set(re.findall(r"setProperty\('([a-z0-9-]+)', [^)]*\?\? ''\)", text))
    check(
        "stream_player: empty-string resets only referrer/http-proxy/audio-file(s)",
        empty_resets <= {"referrer", "http-proxy", "audio-files", "audio-file"},
        f"found={sorted(empty_resets)}",
    )
    check(
        "stream_player: playlist/cache props applied before player.open",
        text.find("_applyPlaylistAndCacheProperties(url, audioUrl")
        < text.find("player.open(")
        and text.find("_applyPlaylistAndCacheProperties(url, audioUrl") != -1,
    )

    # 2026-12-14 真机三连：YouTube 合流画面轨整下 403（合流
    # 未执行）、audio-add 命令被拒、X dxva2-egl 建不出
    # EGL surface。防回归：googlevideo 分块 Range 下载、
    # 客户端可下载排名、audio-files 预置、EGL 软解阶梯。
    merged = read(MERGED_PLAYBACK)
    check(
        "merged_playback: googlevideo downloads use bounded Range chunks",
        "isGoogleVideoHost" in merged
        and "chunkRangeHeader" in merged
        and "addRangeQueryParam" in merged
        and "'Range'" in merged,
    )
    yt = read(YOUTUBE_RESOLVER)
    check(
        "youtube: downloadable-client rank beats ANDROID height",
        "youtubeClientDownloadRank" in yt
        and "youtubeCandidateBetter" in yt,
    )
    check(
        "stream_player: external audio preset via audio-files before open",
        "audioFilesPresetCommands(u)" in text
        and "'change-list', 'audio-files', 'append', u" in text
        and "audioFilesPropertyValue" not in text
        and "getProperty('audio-files')" in text
        and text.find("_applyAudioFilesProperty(playAudioUrl)")
        < text.find("player.open(")
        and text.find("_applyAudioFilesProperty(playAudioUrl)") != -1,
    )
    probe = read(PLAYBACK_PROBE)
    check(
        "probe: EGL failure classified, hwdecOff repair ladder",
        "eglSurface" in probe
        and "RepairAction.hwdecOff" in probe
        and "'hwdec'" in text,
    )


# --------------------------------------------------------------- version
def audit_version():
    pubspec = read(PUBSPEC)
    m = re.search(r"^version:\s*(\d+)\.(\d+)\.(\d+)", pubspec, flags=re.M)
    check("pubspec: version parses as semver", m is not None,
          m.group(0) if m else "missing")
    if not m:
        return
    pub = tuple(int(g) for g in m.groups())

    version_dart = read(ROOT / "apps/mobile/lib/core/version.dart")
    vm = re.search(r"appVersion = '(\d+)\.(\d+)\.(\d+)'", version_dart)
    check(
        "version.dart appVersion in sync with pubspec version",
        vm is not None and tuple(int(g) for g in vm.groups()) == pub,
        f"pubspec={'.'.join(map(str, pub))} "
        f"version.dart={vm.group(0) if vm else 'missing'}",
    )

    changelog = read(CHANGELOG)
    # Top entry = first '## ' section; CI stamps pubspec from the tag,
    # so the repo value may lag. Sanity = changelog documents a version
    # at or ahead of pubspec (an Unreleased section counts if it names
    # a version), never behind it.
    top = re.search(r"^## .*$", changelog, flags=re.M)
    section = changelog[top.start():] if top else ""
    next_sec = re.search(r"^## ", section[3:], flags=re.M)
    if next_sec:
        section = section[: next_sec.start() + 3]
    versions = [
        tuple(int(x) for x in v.split("."))
        for v in re.findall(r"v?(\d+\.\d+\.\d+)", section)
    ]
    ok = bool(versions) and max(versions) >= pub
    check(
        "CHANGELOG: top entry at/ahead of pubspec version",
        ok,
        f"pubspec={'.'.join(map(str, pub))} changelog_top_max="
        f"{'.'.join(map(str, max(versions))) if versions else 'none'}",
    )


def audit_features_20261215():
    core = ROOT / "apps/mobile/lib/core"
    def has(name, needle):
        f = core / name
        return f.exists() and needle in read(f)
    check("features: dual-track viable gate present",
          has("youtube_resolver.dart", "dualTrackViable"))
    check("features: diagnostics redaction present",
          has("parse_diagnostics.dart", "redactUrlForDiagnostics"))
    check("slim: cookie upload removed (no self_host.dart)",
          not (core / "self_host.dart").exists())
    check("features: channel health checker present",
          has("channel_health.dart", "ChannelHealth"))
    check("slim: backend gateway removed",
          not (ROOT / "backend").exists())
    # YouTube stability (2026-12-15): bounded-range proxy must
    # keep suffix-range translation + same-egress proxy, and
    # resolver collection must keep its total deadline.
    check("youtube: range proxy suffix+egress present",
          has("range_proxy.dart", "SuffixRange")
          and has("range_proxy.dart", "proxyUrl")
          and has("stream_player.dart", "proxyUrl: egressProxy"))
    check("youtube: collection deadline present",
          has("youtube_resolver.dart", "totalBudget"))
    # Innertube fingerprint (2026-12-15): request builder with
    # Referer/playbackContext, no Sec-Fetch navigate, bot-check
    # circuit breaker so one exit is not hammered by 7 clients.
    check("youtube: innertube fingerprint + bot breaker",
          has("youtube_resolver.dart", "buildYoutubePlayerRequest")
          and has("youtube_resolver.dart", "bot-check circuit breaker")
          and "'Sec-Fetch-Mode': 'navigate'"
              not in read(ROOT / "apps/mobile/lib/core/youtube_resolver.dart"))
    # Resolver egress (2026-12-15): Dart HTTP must share mpv's
    # system-proxy decision via global HttpOverrides; registry
    # ProxyEnable DWORD + PAC fallback; LAN bypass.
    check("egress: resolver HttpOverrides installed",
          has("playback_probe.dart", "installEgressProxyOverride")
          and has("playback_probe.dart", "HttpOverrides.global")
          and "installEgressProxyOverride" in read(ROOT / "apps/mobile/lib/main.dart"))
    check("egress: registry DWORD + PAC + LAN bypass present",
          has("playback_probe.dart", "parseWindowsProxyEnable")
          and has("playback_probe.dart", "parsePacProxy")
          and has("playback_probe.dart", "isPrivateOrLocalHost"))
    # Manual proxy removed (2026-12-25 slimming): no settings
    # entry, no stored proxy field, no manual override of the
    # system-proxy egress decision; network follows the
    # system/user network only. The orphan .sb_manual_proxy
    # file may be named only in app_data's retired-store
    # cleanup list. System-proxy auto-detection above stays.
    lib = ROOT / "apps/mobile/lib"
    banned = ["ManualProxy", "parseManualProxy", "手动代理",
              "Manual proxy", "_enterManualProxy"]
    offenders = []
    for dart in lib.rglob("*.dart"):
        body = read(dart)
        for sym in banned:
            if sym in body:
                offenders.append(f"{dart.name}:{sym}")
        if dart.name != "app_data.dart" and ".sb_manual_proxy" in body:
            offenders.append(f"{dart.name}:.sb_manual_proxy")
    check("egress: manual proxy removed, no entry/field left",
          not offenders
          and "'.sb_manual_proxy'" in read(lib / "core/app_data.dart")
          and "cleanupRetiredStores" in read(lib / "main.dart"),
          f"offenders={offenders}")
    # Audio decode mid-playback (2026-12-15): range proxy must
    # distinguish partial-200 (range param) from full-file 200
    # and resume after upstream truncation; audio preset must
    # preset via change-list clr+append raw URL (length-prefix
    # escaping via property stored a bogus %len% filename and
    # broke decode-error recovery reopen; empty-string clear
    # stored an empty filename element);
    # VOD decode errors recover by reopen+seek, capped.
    check("youtube: range proxy partial-200 + resume present",
          has("range_proxy.dart", "upstreamSkipBytes")
          and has("range_proxy.dart", "consecutiveFailures"))
    # Parse-cache stability (2026-12-15): proven entries must
    # survive transient playback errors and worse re-parses;
    # stale fallback + dedupe wired in stream_page; no
    # unconditional invalidate left in the UI.
    page = read(ROOT / "apps/mobile/lib/ui/stream_page.dart")
    check("cache: proven/stale/dedupe stability present",
          has("resolved_stream_cache.dart", "notePlaybackFailure")
          and has("resolved_stream_cache.dart", "CacheFreshness.stale")
          and "markProven" in page
          and "dedupe" in page
          and "ResolvedStreamCache.instance.invalidate" not in page)
    # Watchdog vs in-flight open (2026-12-15): 10s watchdog
    # preempted a 1080p pair open (attach wait up to 16s) and
    # silently downgraded to 360p with no diagnostics; range
    # proxy must expose per-stream counters for decode-error
    # forensics (muxed streams hit it too, not just pairs).
    check("youtube: watchdog open-in-flight + attempt diagnostics",
          has("stream_player.dart", "openInFlight")
          and "watchdog-fallback" in page
          and "play-attempt" in page)
    check("youtube: range proxy counter diagnostics present",
          has("range_proxy.dart", "diagnosticsSnapshot")
          and "diagnosticsSnapshot" in page)
    check("youtube: audio-files list preset + decode recovery",
          has("stream_player.dart", "audioFilesPresetCommands(u)")
          and has("stream_player.dart", "isEmptyExternalFileError")
          and has("stream_player.dart", "shouldRecoverAudioDecode")
          and "setProperty('audio-file'" not in read(STREAM_PLAYER))
    # Local Windows build on VS18/MSVC 14.52 (2026-12-15):
    # webview_windows includes <experimental/coroutine>, which
    # STL1011 makes a hard error unless silenced. The define
    # must sit at directory scope before the plugin subdirs so
    # it reaches plugin targets, not just the runner.
    win_cmake = read(ROOT / "apps/mobile/windows/CMakeLists.txt")
    check("windows: VS18 coroutine deprecation silenced for plugins",
          "_SILENCE_EXPERIMENTAL_COROUTINE_DEPRECATION_WARNINGS"
          in win_cmake
          and win_cmake.index(
              "_SILENCE_EXPERIMENTAL_COROUTINE_DEPRECATION_WARNINGS")
          < win_cmake.index("generated_plugins.cmake"))
    # Live platforms audit (2026-12-16): every platform's live
    # channels must be marked/inferred live so separate-audio
    # probe + watchdog lower-quality/range retries skip them;
    # Bilibili live resolves in-app via getRoomPlayInfo.
    check("live: all-platform isLive marking + bilibili live resolver",
          has("hls_recorder.dart", "effectiveIsLive")
          and has("hls_recorder.dart", "isLiveSourceUrl")
          and has("bilibili_resolver.dart", "getRoomPlayInfo")
          and "effectiveIsLive" in page
          and "!c.isLive && isHlsPlaylistUrl" not in page)
    # Live stall recovery (2026-12-16 device): live flag reaches
    # player (DVR duration is finite, duration-only guess fell
    # into VOD seek recovery), manifest host inferred live for
    # old snapshots, quality cap drops per stall reopen.
    check("live: stall recovery live-edge + default mpv props",
          has("stream_player.dart", "isLivePlaybackUrl")
          and has("stream_player.dart", "livePlaybackProperties")
          and "liveQualityCapBps" not in read(STREAM_PLAYER)
          and has("stream_player.dart", "_audioFilesPresetActive")
          and has("hls_recorder.dart", "manifest.googlevideo.com")
          and "isLive: c.effectiveIsLive" in page
          and "_reResolveLiveOnce" in page)
    # Live room URL helper (2026-12-16): guide dialog entry next
    # to the address bar, paste detection reuses isLiveSourceUrl
    # so the helper and playback layer never disagree on "live".
    check("live: room URL guide + paste detection wired",
          has("live_room_guide.dart", "detectLiveRoomPaste")
          and has("live_room_guide.dart", "isLiveSourceUrl")
          and "showLiveRoomGuide" in page
          and "live_tv_outlined" in page)
    # Live regression (2026-12-16 device): pending live errors
    # must not enter the VOD repair ladder (double-open cut the
    # loading manifest), watchdog re-resolves a fresh manifest
    # before give-up, duplicate selects deduped, no live resume.
    # RTMP push guide (2026-12-16): per-platform how to get own
    # server+key from dashboard, paste split into two fields,
    # key masked; wired into live push page.
    push_page = read(ROOT / "apps/mobile/lib/ui/live_push_page.dart")
    check("push: RTMP guide + paste split wired",
          has("rtmp_push_guide.dart", "detectRtmpPaste")
          and has("rtmp_push_guide.dart", "rtmpPushGuideEntries")
          and "showRtmpPushGuide" in push_page)
    check("live: pending-error gate + watchdog re-resolve first",
          has("stream_player.dart", "livePendingErrorAction")
          and has("stream_player.dart", "liveReResolve")
          and has("stream_player.dart", "shouldIgnoreDuplicateSelect")
          and "player-error-live-pending" in page
          and "duplicate-select-ignored" in page)


# ------------------------------------------------------------ portable
def audit_portable():
    """便携模式（2026-12-19）：数据目录统一走 core/app_data.dart。

    回归风险：新代码直调 path_provider 会让那部分数据悄悄留在系统
    目录，便携包换机器就丢；标记名/目录名与 CI 打包不一致则便携包
    整体失效。目录名绝不能是 data（Flutter 包 data/flutter_assets）。
    """
    app_data = ROOT / "apps/mobile/lib/core/app_data.dart"
    check("portable: app_data.dart exists", app_data.exists())
    if not app_data.exists():
        return
    text = read(app_data)
    check(
        "portable: marker portable.txt + dir portable-data (not data/)",
        "markerFileName = 'portable.txt'" in text
        and "portableDirName = 'portable-data'" in text,
    )
    check(
        "portable: exe-dir marker check + writable probe + fallback flag",
        "Platform.resolvedExecutable" in text
        and ".sb_write_probe" in text
        and "portableFallbackReason" in text,
    )
    # 全 lib 除 app_data.dart 外不许直调三个目录 API。
    offenders = []
    for dart in (ROOT / "apps/mobile/lib").rglob("*.dart"):
        if dart.name == "app_data.dart":
            continue
        body = read(dart)
        for fn in ("getApplicationDocumentsDirectory",
                   "getApplicationSupportDirectory",
                   "getTemporaryDirectory",
                   "Directory.systemTemp"):
            if fn in body:
                offenders.append(f"{dart.name}:{fn}")
    check(
        "portable: no direct path_provider/systemTemp dir calls outside app_data.dart",
        not offenders,
        f"offenders={offenders}",
    )
    workflow = read(WORKFLOW)
    check(
        "portable: release.yml builds portable zip with marker + readme",
        "screenbridge-windows-portable-unsigned.zip" in workflow
        and "portable.txt" in workflow
        and "PORTABLE_README.txt" in workflow
        and "portable.txt leaked into regular bundle" in workflow,
    )
    check(
        "portable: desktop/PORTABLE_README.txt exists with SmartScreen note",
        (ROOT / "desktop/PORTABLE_README.txt").exists()
        and "SmartScreen" in read(ROOT / "desktop/PORTABLE_README.txt"),
    )
    main_dart = read(ROOT / "apps/mobile/lib/main.dart")
    support = read(ROOT / "apps/mobile/lib/core/support.dart")
    check(
        "support email is admin@lnjianlong.com (not old 879879)",
        "admin@lnjianlong.com" in support and "879879" not in support
        and "879879" not in read(ROOT / "PRIVACY.md")
        and "879879" not in read(ROOT / "desktop/PORTABLE_README.txt")
        and "879879" not in read(ROOT / "desktop/WINDOWS_README.txt"),
    )
    check(
        "portable: main.dart inits AppData before reading prefs",
        "await AppData.init();" in main_dart
        and main_dart.find("await AppData.init();")
        < main_dart.find("S.loadPersistedLang"),
    )


# ------------------------------------------------- signing + login audit
def audit_signing_login():
    """2026-12-23: signature conflicts kept forcing uninstall +
    data loss, and Google OAuth blocked embedded-WebView logins.

    - debug/profile must sign with the release key when present,
      else `flutter run` over the release app conflicts and the
      Flutter tool auto-uninstalls it (data wipe).
    - CI must fail early when the keystore secret is missing
      (no misleading debug-signing fallback) and stamp
      version: <tag>+<run_number> so versionCode is monotonic.
    - Android login pages share the Firefox UA (Google blocks
      desktop-Chrome-UA WebViews), allow third-party cookies,
      and support OAuth popup windows.
    - allowBackup stays explicit with backup rules that keep
      WebView cookies out of cloud/device-transfer backups.
    """
    gradle = read(GRADLE)
    check(
        "signing: debug/profile use release key when keystore present",
        gradle.count('signingConfig = signingConfigs.getByName("release")') == 3
        and "releaseKeyFile.exists()" in gradle,
    )
    # CI 2026-12-23 #48: bare `profile {` in buildTypes is a Kotlin DSL
    # script compilation error (type-safe accessors exist only for
    # AGP's debug/release; Flutter creates profile at apply time, so
    # it must be addressed via getByName). Same for any custom name.
    check(
        "gradle: no bare custom buildType accessor (use getByName)",
        not re.search(r"(?m)^\s*(profile|staging|qa)\s*\{", gradle)
        and 'getByName("profile")' in gradle,
    )
    workflow = read(WORKFLOW)
    check(
        "signing: CI fails early without keystore secret (no debug fallback)",
        "APK will use debug signing" not in workflow
        and "ANDROID_KEYSTORE_B64 secret is not set" in workflow,
    )
    check(
        "version: CI stamps +run_number in both jobs (monotonic versionCode)",
        workflow.count("+${{ github.run_number }}") >= 4,
        f"count={workflow.count('+${{ github.run_number }}')}",
    )
    manifest = read(
        ROOT / "apps/mobile/android/app/src/main/AndroidManifest.xml")
    check(
        "backup: allowBackup explicit + backup/data-extraction rules wired",
        'android:allowBackup="true"' in manifest
        and "@xml/backup_rules" in manifest
        and "@xml/data_extraction_rules" in manifest
        and (ROOT / "apps/mobile/android/app/src/main/res/xml/"
             "backup_rules.xml").exists()
        and (ROOT / "apps/mobile/android/app/src/main/res/xml/"
             "data_extraction_rules.xml").exists(),
    )
    gitignore = read(ROOT / ".gitignore")
    check(
        "signing: keystore/key.properties gitignored",
        "*.jks" in gitignore and "key.properties" in gitignore,
    )
    login_activity = read(
        ROOT / "apps/mobile/android/app/src/main/kotlin/io/screenbridge/"
        "screenbridge_mobile/web/WebLoginActivity.kt")
    bridge = read(
        ROOT / "apps/mobile/android/app/src/main/kotlin/io/screenbridge/"
        "screenbridge_mobile/web/DouyinWebBridge.kt")
    check(
        "login: third-party cookies on login page + hidden bridge",
        "setAcceptThirdPartyCookies" in login_activity
        and bridge.count("setAcceptThirdPartyCookies") >= 2,
    )
    check(
        "login: OAuth popup windows + done confirmation in login activity",
        "setSupportMultipleWindows(true)" in login_activity
        and "onCreateWindow" in login_activity
        and "confirmDone" in login_activity,
    )
    ua = read(ROOT / "apps/mobile/lib/core/web_login_ua.dart")
    platform_page = read(ROOT / "apps/mobile/lib/ui/platform_login_page.dart")
    check(
        "login: shared Firefox UA for retained regional platforms",
        "Firefox/" in ua
        and "androidWebLoginUa" in platform_page
        and "cookieLoginMobileUa" not in ua,
    )
    # YouTube/Google 登录入口已撤除（Google 拦截 WebView
    # 登录，Firefox UA 实测无效）：登录页/状态文件不得回来，
    # 设置与解析器不得再引用借登录态重试；游客解析保留。
    yt_resolver = read(YOUTUBE_RESOLVER)
    settings = read(ROOT / "apps/mobile/lib/ui/settings_page.dart")
    check(
        "login: YouTube/Google login entry removed (guest only)",
        not (ROOT / "apps/mobile/lib/ui/youtube_login_page.dart").exists()
        and not (ROOT / "apps/mobile/lib/core/"
                 "youtube_login_state.dart").exists()
        and "YoutubeLogin" not in yt_resolver
        and "youtubeAuth" not in yt_resolver
        and "YoutubeLogin" not in settings
        and "登录 YouTube" not in settings,
    )
    platform_login = read(
        ROOT / "apps/mobile/lib/core/platform_login.dart")
    # 安卓分享走系统面板（2026-12-25 东培要求与系统相册一致）：
    # ShareFlow 在 Android 直接 shareFile→ACTION_SEND chooser，
    # 原生层带 ClipData 授权；自建渠道列表只留 Windows。
    share_flow = read(ROOT / "apps/mobile/lib/ui/share_flow.dart")
    adb_bridge = read(
        ROOT / "apps/mobile/android/app/src/main/kotlin/io/screenbridge/"
        "screenbridge_mobile/adb/AdbBridge.kt")
    check(
        "share: Android uses system chooser (ACTION_SEND+ClipData grant)",
        "_systemShare" in share_flow
        and "'shareFile'" in share_flow
        and "ACTION_SEND" in adb_bridge
        and "createChooser" in adb_bridge
        and "ClipData.newUri" in adb_bridge
        and "FLAG_GRANT_READ_URI_PERMISSION" in adb_bridge,
    )
    check(
        "login: retained platforms warn against Google sign-in",
        "googleLoginWarning" in platform_login
        and "不要用 Google 登录" in platform_login
        and "googleLoginWarning" in platform_page,
    )




# ------------------------------------------------- slim (2026-12-25)
def audit_slim():
    """做减法防回归：自建解析网关全套 + 设置推广入口已撤除。

    - 网关文件/目录不得回来：backend/、self_host、parse_backend、
      magnet_client（服务器磁力）、self_host_guide、growth。
    - lib 内不得再出现转交路径符号（RemoteParserResolver /
      resolveViaBackendOrThrow / ParseBackend / preferBackend /
      backendConfigured / PlaybackFallbackStage.backend）。
    - Cookie 不导出：Kotlin 桥不得有 getCookie/导出通道。
    - 孤儿配置清理在位（.sb_parse_backend/.sb_growth 只删这两项）。
    - 设置页不得再有解析服务/配对/取 Cookie/推广入口。
    """
    lib = ROOT / "apps/mobile/lib"
    gone = [
        ROOT / "backend",
        lib / "core/self_host.dart",
        lib / "core/parse_backend.dart",
        lib / "core/magnet_client.dart",
        lib / "core/growth.dart",
        lib / "ui/self_host_guide.dart",
    ]
    check("slim: gateway/promo files removed",
          not any(p.exists() for p in gone),
          f"present={[str(p.relative_to(ROOT)) for p in gone if p.exists()]}")
    banned = ["RemoteParserResolver", "resolveViaBackendOrThrow",
              "ParseBackend", "preferBackend", "backendConfigured",
              "PlaybackFallbackStage.backend", "SelfHostClient",
              "PairingPayload", "cookieLoginTargets", "openCookieLoginPage",
              "MagnetClient", "GatewayMagnetPage", "Growth."]
    offenders = []
    for dart in lib.rglob("*.dart"):
        if dart.name == "l10n.dart":
            continue  # 历史里程碑译文保留
        body = read(dart)
        for sym in banned:
            if sym in body:
                offenders.append(f"{dart.name}:{sym}")
    check("slim: no gateway hand-off symbols in lib",
          not offenders, f"offenders={offenders}")
    bridge = read(ROOT / "apps/mobile/android/app/src/main/kotlin/io/"
                  "screenbridge/screenbridge_mobile/web/DouyinWebBridge.kt")
    login_activity = read(ROOT / "apps/mobile/android/app/src/main/kotlin/io/"
                          "screenbridge/screenbridge_mobile/web/"
                          "WebLoginActivity.kt")
    check("slim: cookie never exported from WebView (Kotlin)",
          "getCookie" not in bridge and "getCookie" not in login_activity
          and "EXPORT_COOKIES" not in login_activity
          and "openCookieLoginPage" not in bridge)
    app_data = read(lib / "core/app_data.dart")
    main_dart = read(lib / "main.dart")
    check("slim: retired-store orphan cleanup wired",
          "retiredStoreFiles" in app_data
          and "'.sb_parse_backend'" in app_data
          and "'.sb_growth'" in app_data
          and "'.sb_manual_proxy'" in app_data
          and "cleanupRetiredStores" in main_dart)
    settings = read(lib / "ui/settings_page.dart")
    check("slim: settings has no parser/pairing/cookie/promo entries",
          all(s not in settings for s in
              ["解析服务（可选）", "配对自建网关", "登录取 Cookie",
               "给项目点个 Star", "推荐给朋友"])
          and "全部功能已免费开放" in settings)
    home = read(lib / "ui/home_page.dart")
    check("slim: home has no self-host card",
          "_selfHostCard" not in home and "自建配置" not in home)
    pubspec = read(PUBSPEC)
    check("slim: share_plus dependency removed",
          "share_plus" not in pubspec)
    # 完全免费化一致性（2026-12-29）：门控恒真 + README 无现行价格
    lic = read(lib / "core/license.dart")
    readme = read(ROOT / "README.md")
    check("free: allFree gate on, README has no current price",
          "static const bool allFree = true" in lic
          and "19.99" not in readme and "99.99" not in readme
          and "完全免费" in readme)


def main():
    for path in [GRADLE, WORKFLOW, CMAKE, BRIDGE_CPP, SCRIPT_SH, SCRIPT_PS1,
                 PUBSPEC, CHANGELOG, STREAM_PLAYER, MERGED_PLAYBACK,
                 YOUTUBE_RESOLVER, PLAYBACK_PROBE]:
        if not path.exists():
            check(f"exists: {path.relative_to(ROOT)}", False, "missing")
    if any(not ok for _, ok, _ in results):
        print("\nAUDIT FAILED (missing files)")
        return 1

    gradle_ndk = audit_gradle()
    audit_workflow(gradle_ndk)
    audit_native()
    audit_scripts()
    audit_stream_player()
    audit_portable()
    audit_features_20261215()
    audit_signing_login()
    audit_slim()
    audit_version()

    failed = [name for name, ok, _ in results if not ok]
    print()
    if failed:
        print(f"AUDIT FAILED: {len(failed)}/{len(results)} checks failed")
        for name in failed:
            print(f"  - {name}")
        return 1
    print(f"AUDIT PASSED: {len(results)}/{len(results)} checks")
    return 0


if __name__ == "__main__":
    sys.exit(main())
