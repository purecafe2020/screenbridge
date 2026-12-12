import 'dart:async';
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
      ),
    );
  }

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

  /// 网络/缓冲属性（播放器级，每次 open 复位）：
  /// - network-timeout：media_kit 默认 5 秒，googlevideo 等
  ///   海外 CDN 首字节慢时会被误杀，放宽到 15 秒；
  /// - stream-lavf-o reconnect：连接被掐时 ffmpeg 自动重连
  ///   续传，而不是整条流死掉一直缓冲；
  /// - cache-pause-initial=no + cache-pause-wait=1：有首帧就
  ///   先出画，不等缓冲攒满（mpv 默认 cache-pause 会等）；
  /// - demuxer-readahead-secs：预读更积极，抗限速抖动。
  /// 属性写入失败不拖垮播放，由看门狗/错误诊断兜底。
  Future<void> _applyNetworkProperties() async {
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    const props = <String, String>{
      'network-timeout': '15',
      'stream-lavf-o':
          'reconnect=1,reconnect_streamed=1,reconnect_delay_max=5',
      'cache-pause-initial': 'no',
      'cache-pause-wait': '1',
      'demuxer-readahead-secs': '10',
      'cache-secs': '60',
    };
    for (final e in props.entries) {
      try {
        await platform.setProperty(e.key, e.value);
      } catch (_) {}
    }
  }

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

  /// 播放器错误流（mpv 报错原文）：UI 必须呈现/据此回退，
  /// 不能让用户对着黑屏猜。
  Stream<String> get errorStream => player.stream.error;

  /// 点播播完事件（连播下一频道用）。
  Stream<bool> get completedStream => player.stream.completed;

  Duration get position => player.state.position;
  Duration get duration => player.state.duration;

  /// 从当前播放画面截一帧，返回 JPEG 字节；播放未就绪时返回 null。
  Future<Uint8List?> screenshot() => player.screenshot();

  void dispose() => player.dispose();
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
