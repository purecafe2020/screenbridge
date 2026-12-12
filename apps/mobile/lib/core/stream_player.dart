import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:media_kit/media_kit.dart';

import 'l10n.dart';
import 'tls_ca.dart';

/// 封装 media_kit 播放器：真正播放 HLS/IPTV 流，并从当前播放画面截图。
///
/// 为什么不用原来的 TS 分段取帧：那是 hack，直播流分段滑动、常取不到。
/// 播放器把画面真正解出来，screenshot() 抓的就是用户眼前看到的这一帧。
///
/// 播放器化（2026-12-11）：对外暴露位置/时长/缓冲/播放状态流与
/// seek、倍速，UI 层据此做全屏、进度条、频道切换等完整播放器操作。
class StreamPlayer {
  late final Player player;

  StreamPlayer() {
    player = Player(
      configuration: const PlayerConfiguration(
        // demuxer 前后缓冲：16MB 对 1080p 合流（画面+声音两条
        // 连接）太小，googlevideo 限速下容易反复缓冲；32MB
        // 平衡内存与抗抖动。
        bufferSize: 32 * 1024 * 1024,
        // warn 级日志进环形缓冲：播放失败诊断要带 mpv/ffmpeg
        // 真实报错（TLS/403/超时/无效选项），不能只报「一直缓冲」
        // 让用户对着黑屏猜（2026-12-12 Windows 真机）。
        logLevel: MPVLogLevel.warn,
      ),
    );
    _logSub = player.stream.log.listen((log) {
      _recentLogs.add('${log.level} [${log.prefix}] ${log.text.trim()}');
      if (_recentLogs.length > 60) {
        _recentLogs.removeRange(0, _recentLogs.length - 60);
      }
    });
  }

  final List<String> _recentLogs = [];
  StreamSubscription<PlayerLog>? _logSub;

  /// 最近的 mpv 日志行（诊断用，调用方负责脱敏截断）。
  List<String> get recentLogLines => List.unmodifiable(_recentLogs);

  /// 打开代次：快速切频道时让旧的合流音轨挂载流程自动作废，
  /// 避免把上一条的声音轨挂到新画面上。
  int _openGen = 0;

  /// 打开一个流地址并开始播放。master playlist 由 libmpv 自己选码率。
  /// [headers] 透传给 libmpv（如 B 站 CDN 要求的 Referer 防盗链头）。
  ///
  /// 真合流：[audioUrl] 非空时 [url] 是纯画面流，打开后以 libmpv
  /// 外挂音轨（audio-add）挂上独立声音流同播，seek/倍速/熄屏由
  /// libmpv 统一同步。[audioHeaders] 与 [headers] 合并透传
  /// （libmpv 的 http-header-fields 是播放器级属性，音轨共用）。
  /// 返回声音轨是否挂载成功：无需合流时恒 true；挂载失败返回
  /// false，UI 必须如实提示，不能静默无声播放。
  /// CA 包路径缓存（全进程只解一次）。
  static Future<String?>? _caPathFuture;

  Future<bool> open(
    String url, {
    Map<String, String>? headers,
    String audioUrl = '',
    Map<String, String>? audioHeaders,
    bool tlsVerify = true,
  }) async {
    final gen = ++_openGen;
    await _applyNetworkProperties();
    await _applyTlsProperties(tlsVerify);
    final merged = mergePlaybackHeaders(headers, audioHeaders);
    // User-Agent / Referer 必须走 mpv 专用属性：塞进
    // http-header-fields 会与 mpv 自己发的那份重复，抖音 CDN /
    // googlevideo 可能按先到的 libmpv UA 判定并拒绝（2026-12-12
    // 真机：抖音与 YouTube 合流解析成功却播不出，Facebook 无头
    // 要求则秒播）。其余头仍走 http-header-fields。
    final split = splitPlaybackHeaders(merged);
    await _applyHeaderProperties(split);
    await player.open(
        Media(url, httpHeaders: split.rest.isEmpty ? null : split.rest));
    if (audioUrl.isEmpty) return true;
    // 画面先播起来再挂音轨：挂载验证最长数秒，不能让画面
    // 等声音（合流黑屏缓冲的体感来源之一）。
    try {
      await player.play();
    } catch (_) {}
    final ok = await _attachExternalAudio(audioUrl, gen);
    if (!ok && gen == _openGen) {
      // 音轨挂不上也不能把画面卡住：确保画面继续播，UI 如实提示无声。
      try {
        await player.play();
      } catch (_) {}
    }
    return ok;
  }

  /// 网络属性（播放器级，每次 open 复位）：只保留最小已知
  /// 良好集。2026-12-12 Windows 真机：X 与 YouTube 在 PC 上
  /// 解析成功却一直缓冲不出画，上一版新增的 stream-lavf-o
  /// reconnect / cache-pause-wait / demuxer-readahead-secs /
  /// cache-secs 是首要嫌疑（单个 lavf 选项不被捆绑 ffmpeg
  /// 接受时 open 静默失败、永远缓冲）；mpv 本身默认已带
  /// reconnect=1，重复设置无收益。只留 network-timeout
  /// （media_kit 默认 5 秒对海外 CDN 太短）与
  /// cache-pause-initial=no（有首帧先出画）。
  /// 系统代理：libmpv 不读 Windows 系统代理，海外 CDN 在
  /// 需代理的网络下会一直缓冲（WebView2/Dart 能通、mpv
  /// 不通正是此形态），检测到代理时喂 http-proxy。
  Future<void> _applyNetworkProperties() async {
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    _proxyFuture ??= detectSystemProxy();
    final proxy = await _proxyFuture;
    for (final e in playbackNetworkProperties(proxy: proxy).entries) {
      try {
        await platform.setProperty(e.key, e.value);
      } catch (_) {}
    }
  }

  static Future<String?>? _proxyFuture;

  /// TLS 属性：默认开启证书校验并喂内置 Mozilla CA 包
  /// （tls-ca-file）——捆绑 libmpv 在 Windows 上不读系统证书库，
  /// googlevideo 等链会校验失败（2026-12-12 真机）。[tlsVerify]
  /// 为 false 仅用于证书失败后的单次兜底重试（UI 层控制、
  /// 如实提示）；每次 open 都按入参复位，不会全局静默关闭。
  /// 播放器级属性，画面流/合流音轨/合成流/直播一并覆盖。
  Future<void> _applyTlsProperties(bool tlsVerify) async {
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    try {
      if (tlsVerify) {
        _caPathFuture ??= ensureCaBundlePath();
        final caPath = await _caPathFuture;
        if (caPath != null) {
          await platform.setProperty('tls-ca-file', caPath);
        }
      }
      await platform.setProperty('tls-verify', tlsVerify ? 'yes' : 'no');
    } catch (_) {
      // 属性写入失败不拖垮播放，由错误诊断如实呈现。
    }
  }

  /// 把 UA/Referer 写进 mpv 属性（播放器级，画面与外挂音轨共用）。
  /// 本次没给就复位，避免上一个频道的头串到下一个频道。
  Future<void> _applyHeaderProperties(PlaybackHeaderSplit split) async {
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    try {
      await platform.setProperty('user-agent', split.userAgent ?? 'mpv');
      await platform.setProperty('referrer', split.referrer ?? '');
    } catch (_) {
      // 属性写入失败不拖垮播放：http-header-fields 里已不含这两项，
      // 最坏退化为无 UA/Referer，由错误诊断如实呈现。
    }
  }

  /// 等画面文件加载出轨信息后再 audio-add（文件未加载时 mpv 会
  /// 拒绝外挂音轨），并以 mpv 实际轨列表验证挂载成功——
  /// media_kit 的选中状态是乐观更新，不能当成功依据。
  /// 纯画面流本身没有音频轨，轨列表出现音频轨即挂载成功。
  Future<bool> _attachExternalAudio(String audioUrl, int gen) async {
    bool audioPresent() => player.state.tracks.audio.isNotEmpty;
    // 等文件加载（出现轨信息或时长）；超时也继续尝试挂载一次
    final loadDeadline = DateTime.now().add(const Duration(seconds: 4));
    while (DateTime.now().isBefore(loadDeadline)) {
      if (gen != _openGen) return false;
      if (player.state.tracks.video.isNotEmpty ||
          player.state.duration > Duration.zero) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    for (var attempt = 0; attempt < 2; attempt++) {
      if (gen != _openGen) return false;
      try {
        await player.setAudioTrack(
          AudioTrack.uri(audioUrl, title: 'external-audio'),
        );
      } catch (_) {
        // mpv 拒绝时下面轨列表验证会判失败，走重试/如实返回
      }
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (DateTime.now().isBefore(deadline)) {
        if (gen != _openGen) return false;
        if (audioPresent()) return true;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    return audioPresent();
  }

  Future<void> play() => player.play();
  Future<void> pause() => player.pause();

  /// 跳到指定位置（点播）；直播流调用无效，UI 层应隐藏进度条。
  Future<void> seek(Duration position) => player.seek(position);

  /// 播放倍速（0.5 / 1.0 / 1.25 / 1.5 / 2.0 等）。
  Future<void> setRate(double rate) => player.setRate(rate);

  /// 音量 0–100（音频焦点压低时用）。
  Future<void> setVolume(double volume) => player.setVolume(volume);

  /// 熄屏播放时关视频轨只解音频（省电）；回前台恢复自动选轨。
  Future<void> setVideoEnabled(bool enabled) => player.setVideoTrack(
        enabled ? VideoTrack.auto() : VideoTrack.no(),
      );

  // —— 状态流：UI 的唯一真相来源，避免手写状态与播放器脱节 ——
  Stream<bool> get playingStream => player.stream.playing;
  Stream<Duration> get positionStream => player.stream.position;
  Stream<Duration> get durationStream => player.stream.duration;
  Stream<bool> get bufferingStream => player.stream.buffering;

  /// 已缓冲到的位置（点播时可画缓冲段；直播通常为 0/无意义）。
  Stream<Duration> get bufferStream => player.stream.buffer;

  /// mpv cache-buffering-state（0–100）：缓冲填充百分比，
  /// 时长未知（直播/首帧前）时作缓冲进度指示。
  Stream<double> get bufferingPercentageStream =>
      player.stream.bufferingPercentage;

  /// 播放器错误流（mpv 报错原文）：UI 必须呈现/据此回退，
  /// 不能让用户对着黑屏猜。
  Stream<String> get errorStream => player.stream.error;

  /// 点播播完事件（连播下一频道用）。
  Stream<bool> get completedStream => player.stream.completed;

  Duration get position => player.state.position;
  Duration get duration => player.state.duration;
  Duration get buffered => player.state.buffer;
  double get bufferingPercentage => player.state.bufferingPercentage;

  /// 从当前播放画面截一帧，返回 JPEG 字节；播放未就绪时返回 null。
  Future<Uint8List?> screenshot() => player.screenshot();

  void dispose() {
    _logSub?.cancel();
    player.dispose();
  }
}

/// 是否直播：libmpv 对直播 HLS 通常报时长 0（或未知），
/// 此时没有可拖的进度条，UI 显示「直播中」。
bool isLiveDuration(Duration duration) => duration <= Duration.zero;

/// 频道切换的下标计算：delta 为 +1/-1，首尾循环。
/// count<=0 或 current 不在范围内时返回 -1（不切换）。
int nextChannelIndex(int current, int count, int delta) {
  if (count <= 0 || current < 0 || current >= count) return -1;
  return (current + delta) % count;
}

/// 播放时间格式化：m:ss，超过一小时为 h:mm:ss。
String formatPlaybackTime(Duration d) {
  if (d.isNegative) d = Duration.zero;
  final h = d.inHours;
  final m = d.inMinutes % 60;
  final s = d.inSeconds % 60;
  final ss = s.toString().padLeft(2, '0');
  if (h > 0) return '$h:${m.toString().padLeft(2, '0')}:$ss';
  return '$m:$ss';
}

/// 合并画面头与声音头（纯函数）：键名大小写不敏感去重，
/// 声音头覆盖同名画面头（同源解析器给的通常一致）。
Map<String, String> mergePlaybackHeaders(
  Map<String, String>? headers,
  Map<String, String>? audioHeaders,
) {
  final out = <String, String>{};
  final seen = <String, String>{}; // 小写键 -> 实际键
  for (final map in [headers, audioHeaders]) {
    if (map == null) continue;
    for (final e in map.entries) {
      final lower = e.key.toLowerCase();
      final prev = seen[lower];
      if (prev != null && prev != e.key) out.remove(prev);
      seen[lower] = e.key;
      out[e.key] = e.value;
    }
  }
  return out;
}

/// 播放头拆分结果：UA/Referer 走 mpv 属性，其余走 header-fields。
class PlaybackHeaderSplit {
  const PlaybackHeaderSplit({this.userAgent, this.referrer, required this.rest});
  final String? userAgent;
  final String? referrer;
  final Map<String, String> rest;
}

/// 拆分播放头（纯函数，大小写不敏感）。
PlaybackHeaderSplit splitPlaybackHeaders(Map<String, String> headers) {
  String? ua;
  String? referrer;
  final rest = <String, String>{};
  for (final e in headers.entries) {
    switch (e.key.toLowerCase()) {
      case 'user-agent':
        ua = e.value;
      case 'referer':
      case 'referrer':
        referrer = e.value;
      default:
        rest[e.key] = e.value;
    }
  }
  return PlaybackHeaderSplit(userAgent: ua, referrer: referrer, rest: rest);
}

/// 是否 TLS 证书校验类错误（纯函数）：UI 据此决定是否做
/// 「仅本次跳过证书校验」的兜底重试。
bool isTlsCertError(String error) {
  final e = error.toLowerCase();
  if (e.contains('certificate')) return true;
  final tls = e.contains('tls') || e.contains('ssl');
  return tls &&
      (e.contains('verif') ||
          e.contains('handshake') ||
          e.contains('failed'));
}

/// 播放失败诊断（纯函数）：把 mpv 错误原文归类成用户能截图反馈的
/// 一行——原因类别 + 频道类型 + 地址主机 + 错误原文（截断）。
/// 不含完整地址（签名参数不外泄到截图里）。[stageNote] 说明
/// 失败发生在哪个阶段（如已带内置 CA / 跳过校验重试仍失败）。
String formatPlaybackError(
  String error, {
  required String url,
  bool separateAudio = false,
  String group = '',
  String stageNote = '',
}) {
  final e = error.toLowerCase();
  final String kind;
  if (isTlsCertError(error)) {
    kind = S.tr('播放服务器证书校验失败');
  } else if (e.contains('403') || e.contains('forbidden')) {
    kind = S.tr('服务器拒绝了播放请求（403，地址可能已过期或防盗链拦截）');
  } else if (e.contains('404') || e.contains('not found')) {
    kind = S.tr('播放地址不存在（404，内容可能已删除或地址已失效）');
  } else if (e.contains('timed out') ||
      e.contains('timeout') ||
      e.contains('connection') ||
      e.contains('network') ||
      e.contains('resolve')) {
    kind = S.tr('连不上播放服务器（网络问题或地址已失效）');
  } else if (e.contains('failed to open') ||
      e.contains('unrecognized') ||
      e.contains('invalid data') ||
      e.contains('unsupported')) {
    kind = S.tr('播放器打不开这个地址（格式不支持或地址已失效）');
  } else {
    kind = S.tr('播放器报错');
  }
  final host = Uri.tryParse(url)?.host ?? '';
  final type = separateAudio
      ? S.tr('合流频道')
      : (group.isNotEmpty ? group : S.tr('普通频道'));
  final raw = error.trim();
  final clipped = raw.length > 120 ? '${raw.substring(0, 120)}…' : raw;
  return S.tr('播放失败：{kind}{stage}（{type}，{host}）。诊断：{raw}', {
    'kind': kind,
    'stage': stageNote,
    'type': type,
    'host': host.isEmpty ? '-' : host,
    'raw': clipped,
  });
}

/// 播放看门狗回退阶段：出画失败时依次降级，绝不无限转圈。
enum PlaybackFallbackStage {
  /// 原始流（首选清晰度）。
  primary,

  /// 限高重解析（低清晰度配对/合成流）。
  lowerQuality,

  /// 转交用户自己的解析服务。
  backend,

  /// 全部失败，如实报错。
  giveUp,
}

/// 看门狗判定（纯函数）：[elapsed] 为本次 open 后等待时长，
/// [positionAdvanced] 表示播放位置已真正推进（出画证据）。
/// 位置推进过就永不触发；等待超过 [timeout]（默认 10 秒）
/// 还没推进，按当前阶段给出下一级回退动作。
/// [canLowerQuality]：来源支持限高重解析（如 YouTube）；
/// [backendConfigured]：用户配了解析服务。
/// 不可用的阶段自动跳过。
PlaybackFallbackStage? watchdogNextStage({
  required PlaybackFallbackStage stage,
  required Duration elapsed,
  required bool positionAdvanced,
  required bool canLowerQuality,
  required bool backendConfigured,
  Duration timeout = const Duration(seconds: 10),
}) {
  if (positionAdvanced) return null;
  if (elapsed < timeout) return null;
  switch (stage) {
    case PlaybackFallbackStage.primary:
      if (canLowerQuality) return PlaybackFallbackStage.lowerQuality;
      if (backendConfigured) return PlaybackFallbackStage.backend;
      return PlaybackFallbackStage.giveUp;
    case PlaybackFallbackStage.lowerQuality:
      if (backendConfigured) return PlaybackFallbackStage.backend;
      return PlaybackFallbackStage.giveUp;
    case PlaybackFallbackStage.backend:
      return PlaybackFallbackStage.giveUp;
    case PlaybackFallbackStage.giveUp:
      return null;
  }
}

/// 播放网络属性集（纯函数）：最小已知良好集，见
/// _applyNetworkProperties 注释。proxy 非空才加 http-proxy。
Map<String, String> playbackNetworkProperties({String? proxy}) => {
      'network-timeout': '15',
      'cache-pause-initial': 'no',
      if (proxy != null && proxy.isNotEmpty) 'http-proxy': proxy,
    };

/// 从环境变量解析代理（纯函数）：HTTPS_PROXY 优先，
/// 其次 https_proxy / ALL_PROXY / all_proxy / HTTP_PROXY。
/// 无 scheme 时补 http://（mpv http-proxy 要求完整 URL）。
String? parseProxyFromEnv(Map<String, String> env) {
  for (final key in [
    'HTTPS_PROXY',
    'https_proxy',
    'ALL_PROXY',
    'all_proxy',
    'HTTP_PROXY',
    'http_proxy',
  ]) {
    final v = env[key]?.trim() ?? '';
    if (v.isEmpty) continue;
    return v.contains('://') ? v : 'http://$v';
  }
  return null;
}

/// 解析 Windows 系统代理 ProxyServer 注册表值（纯函数）：
/// 形态一 `127.0.0.1:7890`；形态二
/// `http=127.0.0.1:7890;https=127.0.0.1:7890`（取 https 段）。
String? parseWindowsProxyServer(String raw) {
  final v = raw.trim();
  if (v.isEmpty) return null;
  if (!v.contains('=')) {
    return v.contains('://') ? v : 'http://$v';
  }
  String? fallback;
  for (final part in v.split(';')) {
    final kv = part.split('=');
    if (kv.length != 2) continue;
    final host = kv[1].trim();
    if (host.isEmpty) continue;
    final url = host.contains('://') ? host : 'http://$host';
    if (kv[0].trim().toLowerCase() == 'https') return url;
    fallback ??= url;
  }
  return fallback;
}

/// 检测系统代理：环境变量优先；Windows 再读注册表
/// Internet Settings（ProxyEnable=1 时的 ProxyServer）。
/// 任何失败返回 null，绝不拖垮播放。
Future<String?> detectSystemProxy() async {
  try {
    final fromEnv = parseProxyFromEnv(Platform.environment);
    if (fromEnv != null) return fromEnv;
    if (!Platform.isWindows) return null;
    const key =
        r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings';
    final enable = await Process.run(
        'reg', ['query', key, '/v', 'ProxyEnable']);
    if (!'${enable.stdout}'.contains('0x1')) return null;
    final server = await Process.run(
        'reg', ['query', key, '/v', 'ProxyServer']);
    for (final line in '${server.stdout}'.split('\n')) {
      final m = RegExp(r'ProxyServer\s+REG_SZ\s+(.+)$').firstMatch(line);
      if (m != null) return parseWindowsProxyServer(m.group(1)!);
    }
  } catch (_) {}
  return null;
}

/// 把日志行里的完整 URL 脱敏成 scheme://host（纯函数）：
/// 签名参数不进截图诊断。
String redactUrlsInLog(String line) =>
    line.replaceAllMapped(RegExp(r'https?://[^\s]+'), (m) {
      final uri = Uri.tryParse(m.group(0)!);
      if (uri == null || uri.host.isEmpty) return 'https://…';
      return '${uri.scheme}://${uri.host}/…';
    });

/// mpv 日志诊断摘要（纯函数）：取最近的 error/warn 行，
/// 脱敏、截断，最多 [maxLines] 行；无可用行返回空串。
String formatMpvLogDiagnostic(List<String> lines, {int maxLines = 3}) {
  final picked = lines
      .where((l) =>
          l.startsWith('error ') || l.startsWith('warn ') || l.startsWith('fatal '))
      .map((l) => redactUrlsInLog(l.trim()))
      .where((l) => l.isNotEmpty)
      .toList();
  if (picked.isEmpty) return '';
  final tail =
      picked.length > maxLines ? picked.sublist(picked.length - maxLines) : picked;
  return tail
      .map((l) => l.length > 160 ? '${l.substring(0, 160)}…' : l)
      .join(' | ');
}

/// 缓冲进度比例（纯函数）：优先用已缓冲位置/总时长（点播，
/// 与进度条同一坐标）；时长未知（直播/首帧前）时退回 mpv
/// 缓冲填充百分比（0–100）；两者都无数据返回 null，UI 显示
/// 不确定进度（shimmer/转圈），不编造百分比。
double? bufferingFraction({
  required Duration buffered,
  required Duration duration,
  required double percentage,
}) {
  if (duration > Duration.zero && buffered > Duration.zero) {
    return (buffered.inMilliseconds / duration.inMilliseconds)
        .clamp(0.0, 1.0);
  }
  if (percentage > 0) return (percentage / 100).clamp(0.0, 1.0);
  return null;
}

/// 播放引导阶段（状态区阶梯式引导，纯逻辑可单测）：
/// 解析链接 → 连接播放服务器 → 缓冲 → 正在播放。
/// failed 为任一阶段的诚实失败终态；idle 为未开始。
enum PlaybackStage { idle, parsing, parsed, connecting, buffering, playing, failed }

/// 阶段在总进度条中的位置（纯函数）：四段各占 1/4，
/// buffering 段内按缓冲比例推进；返回 null 表示该阶段
/// 进度不可测，UI 用动画不确定进度，不编造百分比。
double? stageProgress(PlaybackStage stage, {double? buffering}) {
  return switch (stage) {
    PlaybackStage.idle => null,
    PlaybackStage.parsing => null, // 解析时长不可测，动画指示
    PlaybackStage.parsed => 0.25,
    PlaybackStage.connecting => null, // 连接时长不可测，动画指示
    PlaybackStage.buffering =>
      buffering == null ? null : 0.5 + 0.4 * buffering.clamp(0.0, 1.0),
    PlaybackStage.playing => 1.0,
    PlaybackStage.failed => null,
  };
}

/// 阶段序号（0=解析 1=连接 2=缓冲 3=播放），UI 画阶梯点用；
/// idle/failed 返回 -1（不画阶梯或整排置灰）。
int stageStepIndex(PlaybackStage stage) {
  return switch (stage) {
    PlaybackStage.parsing || PlaybackStage.parsed => 0,
    PlaybackStage.connecting => 1,
    PlaybackStage.buffering => 2,
    PlaybackStage.playing => 3,
    PlaybackStage.idle || PlaybackStage.failed => -1,
  };
}
