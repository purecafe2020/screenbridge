import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:media_kit/media_kit.dart';
import 'package:path_provider/path_provider.dart';

import 'l10n.dart';
import 'playback_probe.dart';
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

  /// 最近一次 open 的请求形态与代理/头诊断（403 恢复与截图诊断用）。
  PlaybackVariant lastVariant = PlaybackVariant.normal;
  String lastProxyDescription = 'none';
  bool lastProxyUsed = false;
  List<String> lastHeaderNames = const [];

  /// 最近一次外挂音轨挂载的诊断（成功为空）：失败阶段
  /// （画面未加载/挂载被拒/轨未出现）+ mpv 日志摘要，
  /// UI 必须呈现，不能只报「声音轨加载失败」。
  String lastAudioAttachDiagnostic = '';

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
    PlaybackVariant variant = PlaybackVariant.normal,
    PlaybackOptionOverrides overrides = const PlaybackOptionOverrides(),
  }) async {
    final gen = ++_openGen;
    lastVariant = variant;
    await _applyNetworkProperties(url, variant);
    await _applyTlsProperties(tlsVerify);
    final merged = mergePlaybackHeaders(headers, audioHeaders);
    // User-Agent / Referer 必须走 mpv 专用属性：塞进
    // http-header-fields 会与 mpv 自己发的那份重复，抖音 CDN /
    // googlevideo 可能按先到的 libmpv UA 判定并拒绝（2026-12-12
    // 真机：抖音与 YouTube 合流解析成功却播不出，Facebook 无头
    // 要求则秒播）。其余头仍走 http-header-fields。
    var split = splitPlaybackHeaders(merged);
    if (variant == PlaybackVariant.minimalHeaders) {
      // 极简形态：只留 UA（YouTube 地址与签发客户端 UA 绑定，
      // 不能丢），去掉 Referer 与其余自定义头，排除防盗链头
      // 本身触发 CDN 403 的可能。
      // Referer 必须保留：抖音/B站防盗链靠它，极简形态丢掉
      // Referer 等于自断已验证可播的国内路径（回归教训）。
      split = PlaybackHeaderSplit(
          userAgent: split.userAgent, referrer: split.referrer, rest: const {});
    }
    lastHeaderNames = [
      if (split.userAgent != null) 'User-Agent',
      if (split.referrer != null) 'Referer',
      ...split.rest.keys,
    ];
    await _applyHeaderProperties(split);
    await _applyDemuxerProperties(url, audioUrl, overrides);
    await _applyPlaylistAndCacheProperties(url, audioUrl, overrides);
    await _applyHwdecProperties(overrides);
    // 外挂音轨优先走 open 前预置 audio-files：mpv 在加载
    // 画面文件时一并挂音轨，避开 audio-add 命令时机问题
    // （画面未加载完发命令被拒，media_kit command
    // audio-add 报错真机实测 2026-12-14）。预置失败/轨
    // 没出现时仍回退 audio-add 阶梯（_attachExternalAudio）。
    _audioFilePreset = await _applyAudioFilesProperty(audioUrl);
    await player
        .open(Media(url, httpHeaders: split.rest.isEmpty ? null : split.rest));
    lastAudioAttachDiagnostic = '';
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
  Future<void> _applyNetworkProperties(
      String url, PlaybackVariant variant) async {
    _proxyFuture ??= detectSystemProxy();
    final info = await _proxyFuture;
    // noProxy/minimalHeaders 形态与 Dart 直连探测同路：探针能通
    // 而 mpv 403 时，先排除代理出口不同（注册表代理与 TUN/直连
    // 出口 IP 不一致，CDN 按出口判定 403）这一最常见差异。
    // 代理只喂海外 CDN：国内 CDN（抖音/B站/腾讯等）走系统代理
    // 出口会被拒/绕远——抖音 v0.20.2 直连可播、加系统代理后
    // 回归的头号嫌疑。国内主机永远直连，恢复已验证路径。
    final useProxy = shouldUseSystemProxy(
        url: url, variant: variant, hasProxy: info != null);
    lastProxyUsed = useProxy;
    lastProxyDescription = info == null
        ? 'none'
        : '${info.source}:${Uri.tryParse(info.url)?.host ?? '?'}'
            '${useProxy ? '' : '(bypassed)'}';
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    for (final e
        in playbackNetworkProperties(proxy: useProxy ? info?.url : null)
            .entries) {
      try {
        await platform.setProperty(e.key, e.value);
      } catch (_) {}
    }
  }

  static Future<ProxyInfo?>? _proxyFuture;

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

  /// demuxer 形态（每次 open 复位）：YouTube HLS 清单地址
  /// （manifest.googlevideo.com，无 .m3u8 扩展名）会被 ffmpeg
  /// 按 mp4 探测并报 Failed to recognize file format
  /// （2026-12-12 PC 真机），必须强制 hls demuxer；其余地址
  /// 靠 reset-on-next-file 自动恢复，避免上一频道强制形态残留
  /// （空串复位会触发 Unknown lavf format，见纯函数注释）。
  bool _demuxerForcedHls = false;

  Future<void> _applyDemuxerProperties(String url, String audioUrl,
      [PlaybackOptionOverrides overrides =
          const PlaybackOptionOverrides()]) async {
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    // 探针/修复阶梯覆盖：force=true 强制 hls（带自动恢复），
    // force=false 明确不强制（上一文件强制靠 reset 恢复）。
    final props = overrides.forceHlsDemuxer == true
        ? const {
            'demuxer-lavf-format': 'hls',
            'reset-on-next-file': 'demuxer-lavf-format',
          }
        : overrides.forceHlsDemuxer == false
            ? const <String, String>{}
            : playbackDemuxerProperties(url,
                previouslyForced: _demuxerForcedHls, audioUrl: audioUrl);
    for (final e in props.entries) {
      try {
        await platform.setProperty(e.key, e.value);
      } catch (_) {}
    }
    _demuxerForcedHls = props.containsKey('demuxer-lavf-format');
  }

  /// 播放列表安全策略 + 磁盘缓存目录（每次 open 复位，
  /// 画面/外挂音轨共用同一播放器级属性）：
  /// 1. X 的 video.twimg.com master 清单里变体/分段是跨主机
  ///    绝对地址，mpv 默认拒绝「potentially unsafe URL from
  ///    a playlist」直接不出画（2026-12-13 Windows 真机）。
  ///    本播放器只播用户自己解析出的地址，故 http(s) 流放行；
  ///    本地文件（合并产物）复位为 no，不放宽本地播放列表
  ///    读本地文件的面。
  /// 2. media_kit 默认 cache-on-disk=yes 却不给 cache-dir，
  ///    Windows 上 mpv 找不到可写默认目录报「Failed to
  ///    create file cache」，HLS 嵌套连接随之 avformat_open
  ///    失败（同日 YouTube 清单真机）。把 cache-dir 指到
  ///    app support 下自建目录；建不出来就关磁盘缓存
  ///    （内存缓存照常），绝不让缓存目录问题拖垮播放。
  static Future<String?>? _cacheDirFuture;

  Future<void> _applyPlaylistAndCacheProperties(String url, String audioUrl,
      [PlaybackOptionOverrides overrides =
          const PlaybackOptionOverrides()]) async {
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    _cacheDirFuture ??= _ensureMpvCacheDir();
    final cacheDir = await _cacheDirFuture;
    final props = {
      ...playbackPlaylistProperties(url, audioUrl: audioUrl),
      ...playbackCacheProperties(cacheDir),
      if (overrides.loadUnsafePlaylists != null)
        'load-unsafe-playlists': overrides.loadUnsafePlaylists! ? 'yes' : 'no',
      if (overrides.cacheOnDisk == false) 'cache-on-disk': 'no',
    };
    for (final e in props.entries) {
      try {
        await platform.setProperty(e.key, e.value);
      } catch (_) {}
    }
  }

  static Future<String?> _ensureMpvCacheDir() async {
    try {
      final support = await getApplicationSupportDirectory();
      final dir =
          Directory('${support.path}${Platform.pathSeparator}mpv-cache');
      await dir.create(recursive: true);
      return dir.path;
    } catch (_) {
      return null;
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

  bool _audioFilePreset = false;

  /// 硬件解码属性（每次 open 复位）：修复阶梯要求软解时
  /// hwdec=no（EGL/dxva2 互操作失败），否则恢复 auto-safe
  /// 默认，不让一次软解污染后续频道。
  Future<void> _applyHwdecProperties(PlaybackOptionOverrides overrides) async {
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    for (final e in playbackHwdecProperties(overrides).entries) {
      try {
        await platform.setProperty(e.key, e.value);
      } catch (_) {}
    }
  }

  /// 预置/清除外挂音轨文件列表（每次 open 都写，防上一
  /// 频道音轨串到下一频道）。返回是否成功写入非空值。
  Future<bool> _applyAudioFilesProperty(String audioUrl) async {
    final platform = player.platform;
    if (platform is! NativePlayer) return false;
    try {
      await platform.setProperty(
          'audio-files', audioFilesPropertyValue(audioUrl));
      return audioUrl.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// 等画面文件真正加载后再 audio-add，并以 mpv 实际轨列表
  /// 验证挂载成功。两个真机教训（2026-12-12 Windows 合流/
  /// X 独立音轨无声）：
  /// 1. media_kit 的 Tracks 默认含 auto/no 占位轨，旧验证
  ///    `tracks.audio.isNotEmpty` 恒真——挂载失败也报成功，
  ///    UI 从不提示，用户只听到无声。必须认真实轨 id。
  /// 2. 旧等待条件同样被占位轨秒满足，audio-add 在文件
  ///    加载完成前发出，mpv 可能丢弃。必须等真实画面轨/
  ///    时长/位置出现再挂。
  Future<bool> _attachExternalAudio(String audioUrl, int gen) async {
    bool audioPresent() =>
        hasRealTrackId(player.state.tracks.audio.map((t) => t.id));
    bool videoLoaded() =>
        hasRealTrackId(player.state.tracks.video.map((t) => t.id)) ||
        player.state.duration > Duration.zero ||
        player.state.position > Duration.zero;
    // audio-files 预置成功时音轨随画面一并加载：先等真实
    // 音轨出现（与画面加载同一窗口），出现即成功，不再发
    // audio-add 命令；没出现才落到下面的命令阶梯。
    if (_audioFilePreset) {
      final presetDeadline = DateTime.now().add(const Duration(seconds: 8));
      while (DateTime.now().isBefore(presetDeadline)) {
        if (gen != _openGen) return false;
        if (audioPresent()) {
          lastAudioAttachDiagnostic = '';
          return true;
        }
        if (videoLoaded()) break;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      if (audioPresent()) {
        lastAudioAttachDiagnostic = '';
        return true;
      }
    }
    final loadDeadline = DateTime.now().add(const Duration(seconds: 8));
    var loaded = false;
    while (DateTime.now().isBefore(loadDeadline)) {
      if (gen != _openGen) return false;
      if (videoLoaded()) {
        loaded = true;
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    // 画面文件加载后 reset-on-next-file 已把格式选项恢复
    // 默认；外挂音轨本身是无扩展名清单时，挂载前重新强制
    // （同样带自动恢复，不污染下一频道）。
    if (needsForcedHlsDemuxer(audioUrl)) {
      final platform = player.platform;
      if (platform is NativePlayer) {
        for (final e in playbackDemuxerProperties(audioUrl).entries) {
          try {
            await platform.setProperty(e.key, e.value);
          } catch (_) {}
        }
      }
    }
    var rejected = false;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (gen != _openGen) return false;
      if (audioPresent()) {
        lastAudioAttachDiagnostic = '';
        return true;
      }
      try {
        await player.setAudioTrack(
          AudioTrack.uri(audioUrl, title: 'external-audio'),
        );
      } catch (_) {
        rejected = true;
        // mpv 拒绝时下面轨列表验证会判失败，走重试/如实返回
      }
      final deadline = DateTime.now().add(const Duration(seconds: 4));
      while (DateTime.now().isBefore(deadline)) {
        if (gen != _openGen) return false;
        if (audioPresent()) {
          lastAudioAttachDiagnostic = '';
          return true;
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    final ok = audioPresent();
    lastAudioAttachDiagnostic = ok
        ? ''
        : formatAudioAttachDiagnostic(
            videoLoaded: loaded,
            attachRejected: rejected,
            attempts: 3,
            mpvLog: formatMpvLogDiagnostic(_recentLogs),
          );
    return ok;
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

/// 轨列表里是否有真实轨（纯函数）：media_kit 默认 Tracks
/// 含 auto/no 占位轨，不能把占位当挂载/加载成功证据。
bool hasRealTrackId(Iterable<String> ids) =>
    ids.any((id) => id != 'auto' && id != 'no' && id.isNotEmpty);

/// 外挂音轨挂载失败诊断（纯函数）：报清失败阶段——画面
/// 一直没加载出来（音轨无从挂）、mpv 直接拒绝挂载、还是
/// 挂了但真实音轨始终没出现（地址被 CDN 拒/格式不支持，
/// mpv 日志里通常有 403/格式原文）。
String formatAudioAttachDiagnostic({
  required bool videoLoaded,
  required bool attachRejected,
  required int attempts,
  String mpvLog = '',
}) {
  final stage = !videoLoaded
      ? S.tr('画面轨一直没有加载出来，声音轨无从挂载')
      : attachRejected
          ? S.tr('播放器拒绝挂载声音轨（重试 {n} 次）', {'n': '$attempts'})
          : S.tr('声音轨挂载后始终没有出现（重试 {n} 次，地址可能被拒绝或格式不支持）', {'n': '$attempts'});
  return mpvLog.isEmpty
      ? S.tr('外挂声音轨失败：{stage}', {'stage': stage})
      : S.tr('外挂声音轨失败：{stage}。播放器日志：{log}', {'stage': stage, 'log': mpvLog});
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
  const PlaybackHeaderSplit(
      {this.userAgent, this.referrer, required this.rest});
  final String? userAgent;
  final String? referrer;
  final Map<String, String> rest;
}

/// 不应转发给 mpv 的头：逐跳头与 Range/Host 由 ffmpeg 自己
/// 生成，转发会造成重复/冲突头，CDN 可能直接 403。
const Set<String> _hopByHopHeaders = {
  'host',
  'connection',
  'content-length',
  'range',
  'accept-encoding',
  'transfer-encoding',
};

/// 清洗头值：去掉 CR/LF（畸形头会让 ffmpeg 发出坏请求被
/// CDN 403），首尾空白裁剪。
String sanitizeHeaderValue(String v) =>
    v.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();

/// 拆分播放头（纯函数，大小写不敏感）：UA/Referer 各只保留
/// 一份走 mpv 专用属性，其余去重清洗后走 http-header-fields
/// （media_kit 以 node-array 逐条传，值含逗号安全）。
PlaybackHeaderSplit splitPlaybackHeaders(Map<String, String> headers) {
  String? ua;
  String? referrer;
  final rest = <String, String>{};
  final seenRest = <String>{};
  for (final e in headers.entries) {
    final key = e.key.trim();
    final value = sanitizeHeaderValue(e.value);
    if (key.isEmpty || value.isEmpty) continue;
    switch (key.toLowerCase()) {
      case 'user-agent':
        ua = value;
      case 'referer':
      case 'referrer':
        referrer = value;
      default:
        final lower = key.toLowerCase();
        if (_hopByHopHeaders.contains(lower)) continue;
        if (!seenRest.add(lower)) continue;
        rest[key] = value;
    }
  }
  return PlaybackHeaderSplit(userAgent: ua, referrer: referrer, rest: rest);
}

/// 国内 CDN 主机后缀：这些主机直连已验证可播（抖音/B站/
/// 腾讯/快手/微博/小红书等），系统代理只会帮倒忙。
const List<String> domesticCdnHostSuffixes = [
  'douyin.com',
  'iesdouyin.com',
  'bytedance.com',
  'bytecdn.cn',
  'douyinvod.com',
  'douyinpic.com',
  'snssdk.com',
  'toutiao.com',
  'bilibili.com',
  'bilivideo.com',
  'biliimg.com',
  'hdslb.com',
  'qq.com',
  'qpic.cn',
  'gtimg.cn',
  'weixin.qq.com',
  'kuaishou.com',
  'gifshow.com',
  'kwimgs.com',
  'yximgs.com',
  'weibo.com',
  'weibo.cn',
  'sinaimg.cn',
  'xiaohongshu.com',
  'xhscdn.com',
  'ixigua.com',
  'xigua.com',
  'acfun.cn',
  'mgtv.com',
  'youku.com',
  'iqiyi.com',
  'qiyi.com',
  'v.qq.com',
  'xuexi.cn',
  'cctv.com',
  'cntv.cn',
];

/// 主机是否国内 CDN（纯函数，后缀匹配）。
bool isDomesticCdnHost(String host) {
  final h = host.toLowerCase();
  return domesticCdnHostSuffixes
      .any((suffix) => h == suffix || h.endsWith('.$suffix'));
}

/// 是否给这次播放喂系统代理（纯函数）：仅正常形态 + 有代理
/// + 海外主机。国内主机与本机代理地址永远直连。
bool shouldUseSystemProxy({
  required String url,
  required PlaybackVariant variant,
  required bool hasProxy,
}) {
  if (!hasProxy || variant != PlaybackVariant.normal) return false;
  final host = Uri.tryParse(url)?.host ?? '';
  if (host.isEmpty || host == '127.0.0.1' || host == 'localhost') {
    return false;
  }
  return !isDomesticCdnHost(host);
}

/// 播放请求形态：403 恢复时依次换形态重试。
enum PlaybackVariant {
  /// 正常：系统代理（如有）+ 频道全部播放头。
  normal,

  /// 不走系统代理，与 Dart 直连探测同路。
  noProxy,

  /// 不走代理 + 只留 UA 的极简头。
  minimalHeaders,
}

/// 是否 HTTP 403 类播放错误（纯函数）。
bool isHttp403Error(String error) {
  final e = error.toLowerCase();
  return e.contains('403') || e.contains('forbidden');
}

/// 403 恢复的下一形态（纯函数）：用过代理先去代理，
/// 再极简头；都试过返回 null。
PlaybackVariant? next403Variant({
  required bool proxyUsed,
  required Set<PlaybackVariant> tried,
}) {
  if (proxyUsed && !tried.contains(PlaybackVariant.noProxy)) {
    return PlaybackVariant.noProxy;
  }
  if (!tried.contains(PlaybackVariant.minimalHeaders)) {
    return PlaybackVariant.minimalHeaders;
  }
  return null;
}

/// 头/代理诊断摘要（纯函数）：只报头名与代理来源主机，
/// 不含头值与完整代理地址。
String formatHeaderDiagnostic({
  required List<String> headerNames,
  required String proxyDescription,
  required PlaybackVariant variant,
}) {
  final heads = headerNames.isEmpty ? 'none' : headerNames.join(',');
  return 'variant=${variant.name} proxy=$proxyDescription headers=$heads';
}

/// 地址是否需要强制 HLS demuxer（纯函数）：YouTube 的
/// hlsManifestUrl 在 manifest.googlevideo.com 上、路径形如
/// /api/manifest/hls/...，没有 .m3u8 扩展名，ffmpeg 自动探测
/// 会误判成 mp4 并报 error reading header。普通 .m3u8 地址
/// 探测无误，不强制（最小干预，防回归）。
bool needsForcedHlsDemuxer(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return false;
  final host = uri.host.toLowerCase();
  if (host == 'manifest.googlevideo.com' ||
      host.endsWith('.manifest.googlevideo.com')) {
    return true;
  }
  final path = uri.path.toLowerCase();
  return path.contains('/api/manifest/hls') || path.contains('/manifest/hls');
}

/// 地址路径是否 .m3u8 清单（纯函数）。
bool _isM3u8Path(String url) =>
    (Uri.tryParse(url.trim())?.path.toLowerCase() ?? '').endsWith('.m3u8');

/// demuxer 属性集（纯函数）：强制形态写 hls，否则写空串复位。
/// 外挂音轨是无扩展名清单、画面本身也是 HLS 时一并强制
/// （属性是播放器级的，画面+音轨同为 HLS 才安全）；画面是
/// mp4 等非 HLS 时不强制，免得把画面探坏——那种配对的音轨
/// 清单靠 .m3u8 扩展名自探。合并产物是本地单文件，无音轨，
/// 走复位分支。
Map<String, String> playbackDemuxerProperties(String url,
    {bool previouslyForced = false, String audioUrl = ''}) {
  final force = needsForcedHlsDemuxer(url) ||
      (audioUrl.isNotEmpty &&
          needsForcedHlsDemuxer(audioUrl) &&
          (_isM3u8Path(url) || needsForcedHlsDemuxer(url)));
  if (force) {
    // reset-on-next-file 让 mpv 在本文件结束后把格式选项
    // 自动恢复默认（未设置）。绝不能写空串复位：
    // mpv_set_property_string('') 把选项设成空字符串而非
    // 未设置，lavf 拿空格式名 av_find_input_format 直接
    // fatal「Unknown lavf format」——播过 YouTube 清单后
    // 再播抖音 MP4 全挂（2026-12-13 Windows 真机）。
    return {
      'demuxer-lavf-format': 'hls',
      'reset-on-next-file': 'demuxer-lavf-format',
    };
  }
  // 非强制形态什么都不写：上一文件的强制已由
  // reset-on-next-file 自动恢复，写任何值都是干预。
  return const {};
}

/// 播放列表属性集（纯函数）：任一轨是 http(s) 用户解析流就
/// 放行清单内跨主机绝对地址（X twimg 变体/分段）；纯本地
/// 文件复位为 no。每次 open 都写，防上一频道残留。
Map<String, String> playbackPlaylistProperties(String url,
    {String audioUrl = ''}) {
  bool isHttp(String u) {
    final scheme = Uri.tryParse(u.trim())?.scheme.toLowerCase() ?? '';
    return scheme == 'http' || scheme == 'https';
  }

  return {
    'load-unsafe-playlists': (isHttp(url) || isHttp(audioUrl)) ? 'yes' : 'no',
  };
}

/// 缓存属性集（纯函数）：有可写目录才开磁盘缓存并指明
/// cache-dir；没有就关磁盘缓存只留内存缓存。cache 本身
/// 恒开（media_kit 默认亦开），cache-pause-initial 在
/// 网络属性集里另行控制。
Map<String, String> playbackCacheProperties(String? cacheDir) {
  if (cacheDir == null || cacheDir.isEmpty) {
    return {'cache': 'yes', 'cache-on-disk': 'no'};
  }
  return {'cache': 'yes', 'cache-on-disk': 'yes', 'cache-dir': cacheDir};
}

/// 硬件解码属性集（纯函数）：软解修复时 hwdec=no，
/// 否则 auto-safe（mpv 默认安全档）。每次 open 都写。
Map<String, String> playbackHwdecProperties(
        PlaybackOptionOverrides overrides) =>
    {'hwdec': overrides.hwdecOff == true ? 'no' : 'auto-safe'};

/// audio-files 属性值（纯函数）：mpv 列表选项的字符串形态，
/// 元素内逗号/分号/反斜杠需转义；空地址返回空串（清除
/// 上一频道的外挂音轨，列表选项空=无外挂，语义安全）。
String audioFilesPropertyValue(String audioUrl) {
  final u = audioUrl.trim();
  if (u.isEmpty) return '';
  return u
      .replaceAll(r'\', r'\\')
      .replaceAll(',', r'\,')
      .replaceAll(';', r'\;');
}

/// 是否容器格式识别失败（纯函数）：HLS 清单被误探成 mp4 等。
/// UI 据此改走合流配对等备选流，绝不能误判成证书问题去
/// 跳过校验重试（2026-12-12 PC 真机误分类）。
bool isFormatError(String error) {
  final e = error.toLowerCase();
  return e.contains('failed to recognize file format') ||
      e.contains('error reading header') ||
      e.contains('avformat_open_input') ||
      e.contains('unrecognized') ||
      e.contains('invalid data found');
}

/// 是否 TLS 证书校验类错误（纯函数）：UI 据此决定是否做
/// 「仅本次跳过证书校验」的兜底重试。
bool isTlsCertError(String error) {
  if (isFormatError(error)) return false;
  final e = error.toLowerCase();
  if (e.contains('certificate')) return true;
  final tls = e.contains('tls') || e.contains('ssl');
  return tls &&
      (e.contains('verif') || e.contains('handshake') || e.contains('failed'));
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
  if (isFormatError(error)) {
    kind = S.tr('播放器打不开这个地址（格式不支持或地址已失效）');
  } else if (isTlsCertError(error)) {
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
  final type =
      separateAudio ? S.tr('合流频道') : (group.isNotEmpty ? group : S.tr('普通频道'));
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
  bool bufferingProgress = false,
  Duration timeout = const Duration(seconds: 10),
}) {
  if (positionAdvanced) return null;
  // 缓冲在真实推进（已缓冲位置/百分比增长）说明连接活着，
  // 只是慢：不打断、不降级，给它时间（慢源误杀教训）。
  if (bufferingProgress) return null;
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
      // 每次 open 都写：无代理时写空串复位，避免上一形态/频道
      // 的 http-proxy 残留继续生效。
      'http-proxy': proxy ?? '',
    };

/// 代理信息：规范化后的 URL + 来源（env/registry，诊断用）。
class ProxyInfo {
  const ProxyInfo(this.url, this.source);
  final String url;
  final String source;
}

/// 规范化 mpv http-proxy（纯函数）：mpv/ffmpeg 只认
/// http/https 代理；socks 等 scheme 喂进去会让请求畸形
/// （表现为 403/打不开），直接不用。校验 host 存在。
String? normalizeMpvProxy(String? raw) {
  if (raw == null) return null;
  final v = raw.trim();
  if (v.isEmpty) return null;
  final withScheme = v.contains('://') ? v : 'http://$v';
  final uri = Uri.tryParse(withScheme);
  if (uri == null || uri.host.isEmpty) return null;
  if (uri.scheme != 'http' && uri.scheme != 'https') return null;
  return withScheme;
}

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
    final normalized = normalizeMpvProxy(v);
    if (normalized != null) return normalized;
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
    return normalizeMpvProxy(v);
  }
  String? fallback;
  for (final part in v.split(';')) {
    final kv = part.split('=');
    if (kv.length != 2) continue;
    final host = kv[1].trim();
    if (host.isEmpty) continue;
    final url = normalizeMpvProxy(host);
    if (url == null) continue;
    if (kv[0].trim().toLowerCase() == 'https') return url;
    fallback ??= url;
  }
  return fallback;
}

/// 检测系统代理：环境变量优先；Windows 再读注册表
/// Internet Settings（ProxyEnable=1 时的 ProxyServer）。
/// 任何失败返回 null，绝不拖垮播放。
Future<ProxyInfo?> detectSystemProxy() async {
  try {
    final fromEnv = parseProxyFromEnv(Platform.environment);
    if (fromEnv != null) return ProxyInfo(fromEnv, 'env');
    if (!Platform.isWindows) return null;
    const key =
        r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings';
    final enable =
        await Process.run('reg', ['query', key, '/v', 'ProxyEnable']);
    if (!'${enable.stdout}'.contains('0x1')) return null;
    final server =
        await Process.run('reg', ['query', key, '/v', 'ProxyServer']);
    for (final line in '${server.stdout}'.split('\n')) {
      final m = RegExp(r'ProxyServer\s+REG_SZ\s+(.+)$').firstMatch(line);
      if (m != null) {
        final parsed = parseWindowsProxyServer(m.group(1)!);
        if (parsed != null) return ProxyInfo(parsed, 'registry');
      }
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
          l.startsWith('error ') ||
          l.startsWith('warn ') ||
          l.startsWith('fatal '))
      .map((l) => redactUrlsInLog(l.trim()))
      .where((l) => l.isNotEmpty)
      .toList();
  if (picked.isEmpty) return '';
  final tail = picked.length > maxLines
      ? picked.sublist(picked.length - maxLines)
      : picked;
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
    return (buffered.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0);
  }
  if (percentage > 0) return (percentage / 100).clamp(0.0, 1.0);
  return null;
}

/// 播放引导阶段（状态区阶梯式引导，纯逻辑可单测）：
/// 解析链接 → 连接播放服务器 → 缓冲 → 正在播放。
/// failed 为任一阶段的诚实失败终态；idle 为未开始。
enum PlaybackStage {
  idle,
  parsing,
  parsed,
  connecting,
  buffering,
  playing,
  failed
}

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
