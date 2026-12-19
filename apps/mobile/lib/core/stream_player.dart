import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:media_kit/media_kit.dart';
import 'app_data.dart';

import 'l10n.dart';
import 'parse_diagnostics.dart';
import 'playback_probe.dart';
import 'range_proxy.dart';
import 'tls_ca.dart';

/// 出口（系统代理）决策与探针共用同一份实现，定义在
/// playback_probe.dart；此处 re-export 保持既有 import
/// stream_player.dart 的调用方不变（缺陷 8）。
export 'playback_probe.dart'
    show
        PlaybackVariant,
        ProxyInfo,
        dartProxyDirective,
        describePlaybackProxy,
        detectSystemProxy,
        detectSystemProxyCached,
        domesticCdnHostSuffixes,
        isDomesticCdnHost,
        isTlsCertError,
        normalizeMpvProxy,
        parseProxyFromEnv,
        parseWindowsProxyServer,
        playbackProxyUrl,
        resolvePlaybackProxy,
        shouldUseSystemProxy;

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
    _clock.start();
    // 直播卡顿看门狗的事件入口：mpv 报错/直播流结束（EOF）
    // 不等下一秒采样，立即喂判定（缺陷 1）。
    _errorSub = player.stream.error.listen((e) {
      if (e.trim().isEmpty) return;
      _onStallSample(error: e);
      _maybeRecoverVodInterruption(e);
    });
    _completedSub = player.stream.completed.listen((done) {
      if (done) _onStallSample(ended: true);
    });
  }

  final List<String> _recentLogs = [];
  StreamSubscription<PlayerLog>? _logSub;
  StreamSubscription<String>? _errorSub;
  StreamSubscription<bool>? _completedSub;

  /// 单调时钟（看门狗采样用，不受系统时间调整影响）。
  final Stopwatch _clock = Stopwatch();

  // —— 直播卡顿看门狗（缺陷 1）：已出画的直播流卡住/报错/
  // 断流时，同频道同地址自动重开，退避封顶、次数封顶，
  // 状态如实暴露给 UI（stallStatus/stallStatusStream）。
  // 首次出画前的失败仍归 UI 的回退阶梯，看门狗不抢。
  final StallWatchdog _stallWatchdog = StallWatchdog();
  Timer? _stallTimer;
  _OpenRequest? _lastOpenRequest;
  bool _stallWatchdogEnabled = true;
  bool _stallRecoveryInFlight = false;
  bool _userPaused = false;

  // 点播外挂音轨解码错误恢复：直播看门狗不守点播（重开
  // 丢进度），但合流点播中途 Error decoding audio 时
  // 同请求重开并 seek 回出错位置，进度不丢。次数封顶、
  // 两次恢复间须有真实推进，防坏流死循环重开。
  int _audioDecodeRecoveries = 0;
  Duration _lastAudioRecoveryPosition = Duration.zero;
  bool _audioRecoveryInFlight = false;
  bool _disposed = false;

  /// 看门狗当前状态文案（空 = 无异常）：重连中第几次/已
  /// 放弃/已恢复，UI 应原样呈现，不能静默转圈。
  String stallStatus = '';

  /// 已自动重连次数（当前频道、健康恢复后清零）。
  int get stallReopenAttempts => _stallWatchdog.attempts;

  /// 直播看门狗已试满放弃（UI 据此重解析拿新清单）。
  bool get stallGaveUp => _stallWatchdog.gaveUp;

  final StreamController<String> _stallStatusCtrl =
      StreamController<String>.broadcast();

  /// [stallStatus] 变化流（UI 订阅后刷新状态区）。
  Stream<String> get stallStatusStream => _stallStatusCtrl.stream;

  void _setStallStatus(String status) {
    if (stallStatus == status) return;
    stallStatus = status;
    if (!_stallStatusCtrl.isClosed) _stallStatusCtrl.add(status);
  }

  /// 最近的 mpv 日志行（诊断用，调用方负责脱敏截断）。
  List<String> get recentLogLines => List.unmodifiable(_recentLogs);

  /// 打开代次：快速切频道时让旧的合流音轨挂载流程自动作废，
  /// 避免把上一条的声音轨挂到新画面上。
  int _openGen = 0;

  /// 最近一次 open 的请求形态与代理/头诊断（403 恢复与截图诊断用）。
  PlaybackVariant lastVariant = PlaybackVariant.normal;
  String lastProxyDescription = 'none';
  bool lastProxyUsed = false;
  bool lastRangeProxyUsed = false; // 本次是否走本地中转（诊断）
  List<String> lastHeaderNames = const [];

  /// 最近一次外挂音轨挂载的诊断（成功为空）：失败阶段
  /// （画面未加载/挂载被拒/轨未出现）+ mpv 日志摘要，
  /// UI 必须呈现，不能只报「声音轨加载失败」。
  String lastAudioAttachDiagnostic = '';

  /// 音轨身份诊断（代次/期望外挂轨是否命中/清掉的旧轨 id，
  /// 不含地址）：串台复现时据此判定声音到底是谁的。
  String lastAudioIdentityDiagnostic = '';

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
    bool liveStallWatchdog = true,
    bool isLive = false,
  }) async {
    final request = _OpenRequest(
      url: url,
      headers: headers,
      audioUrl: audioUrl,
      audioHeaders: audioHeaders,
      tlsVerify: tlsVerify,
      variant: variant,
      overrides: overrides,
      isLive: isLive || isLivePlaybackUrl(url),
    );
    _lastOpenRequest = request;
    _stallWatchdogEnabled = liveStallWatchdog;
    _userPaused = false;
    _audioDecodeRecoveries = 0;
    _lastAudioRecoveryPosition = Duration.zero;
    _stallWatchdog.reset();
    _setStallStatus('');
    _armStallTimer();
    return _openInternal(request);
  }

  /// 真正执行一次打开。看门狗重连也走这里（同请求原样
  /// 重开），但不重置看门狗计数——否则重连次数永远封不了顶。
  Future<bool> _openInternal(_OpenRequest request) async {
    final url = request.url;
    final headers = request.headers;
    final audioUrl = request.audioUrl;
    final audioHeaders = request.audioHeaders;
    final tlsVerify = request.tlsVerify;
    final variant = request.variant;
    final overrides = request.overrides;
    final gen = ++_openGen;
    _recentLogs.clear(); // 日志环按 open 清空：诊断不串上一频道
    lastVariant = variant;
    // 切源第一步先摘旧外挂轨+aid 复位：旧轨若留到新文件
    // 加载后，mpv 自动选轨可能优先选它（画面 A 声音 B）。
    await _clearExternalAudioTracks();
    if (gen != _openGen) return false;
    final egressProxy = await _applyNetworkProperties(url, variant);
    if (gen != _openGen) return false;
    await _applyTlsProperties(tlsVerify);
    if (gen != _openGen) return false;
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
    if (gen != _openGen) return false;
    await _applyDemuxerProperties(url, audioUrl, overrides);
    await _applyPlaylistAndCacheProperties(url, audioUrl, overrides);
    await _applyLiveProperties(request);
    await _applyHwdecProperties(overrides);
    if (gen != _openGen) return false;
    // 外挂音轨优先走 open 前预置 audio-files：mpv 在加载
    // 画面文件时一并挂音轨，避开 audio-add 命令时机问题
    // （画面未加载完发命令被拒，media_kit command
    // audio-add 报错真机实测 2026-12-14）。预置失败/轨
    // 没出现时仍回退 audio-add 阶梯（_attachExternalAudio）。
    // googlevideo 地址只认有界 Range：走 loopback 有界代理，
    // mpv 开放式请求不再被 403（画面与外挂音轨同路）。
    var playUrl = url;
    var playAudioUrl = audioUrl;
    // 代理上游出口与 mpv 本应走的出口一致（系统代理决策
    // 结果）：需代理的网络下代理直连 googlevideo 会被拒，
    // 双轨经代理反而比 mpv 直连更差（2026-12-15 审计）。
    // 中转头与 mpv 请求形态一致（split 结果重构）：极简头
    // 形态刚排除的头不能经代理又发回去。
    final proxyHeaders = <String, String>{
      if (split.userAgent != null) 'User-Agent': split.userAgent!,
      if (split.referrer != null) 'Referer': split.referrer!,
      ...split.rest,
    };
    bool viaProxy(String u) =>
        !_isHlsUrl(u) &&
        (needsBoundedRangeProxy(u) || overrides.useRangeProxy == true);
    lastRangeProxyUsed = viaProxy(url) ||
        (audioUrl.isNotEmpty && viaProxy(audioUrl));
    if (viaProxy(url)) {
      playUrl = await BoundedRangeProxy.instance
          .register(url, proxyHeaders, proxyUrl: egressProxy, role: 'video');
    }
    if (audioUrl.isNotEmpty && viaProxy(audioUrl)) {
      playAudioUrl = await BoundedRangeProxy.instance
          .register(audioUrl, proxyHeaders, proxyUrl: egressProxy, role: 'audio');
    }
    final preset = await _applyAudioFilesProperty(playAudioUrl);
    // 代次守卫：属性/代理注册期间用户已切台，旧 open 不得
    // 再把旧地址塞给播放器覆盖新频道；预置结果按代次记，
    // 不写共享字段被新代次误读。
    if (gen != _openGen) return false;
    await player.open(
        Media(playUrl, httpHeaders: split.rest.isEmpty ? null : split.rest));
    lastAudioAttachDiagnostic = '';
    if (playAudioUrl.isEmpty) {
      // 合一流守卫：新文件加载期间旧外挂轨可能迟到出现
      // （audio-files 预置轨标题不是 external-audio，旧清
      // 轨逻辑认不出它）。3 秒内反复按 mpv 原始轨表摘除
      // 全部 external 音轨并 aid=auto，直到确认为空。
      final removed = await _guardMuxedAudio(gen);
      lastAudioIdentityDiagnostic =
          'gen=$gen muxed externalRemoved=${removed.join(',')}';
      return gen == _openGen;
    }
    // 画面先播起来再挂音轨：挂载验证最长数秒，不能让画面
    // 等声音（合流黑屏缓冲的体感来源之一）。
    try {
      await player.play();
    } catch (_) {}
    final ok = await _attachExternalAudio(playAudioUrl, gen, preset: preset);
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
  /// reconnect=1。2026-12-15 深度测试后补全重连项
  /// （见 playbackNetworkProperties），其余仍只留 network-timeout
  /// （media_kit 默认 5 秒对海外 CDN 太短）与
  /// cache-pause-initial=no（有首帧先出画）。
  /// 系统代理：libmpv 不读 Windows 系统代理，海外 CDN 在
  /// 需代理的网络下会一直缓冲（WebView2/Dart 能通、mpv
  /// 不通正是此形态），检测到代理时喂 http-proxy。
  /// 返回本次播放的出口代理（null 直连），供有界 Range
  /// 代理上游同出口使用。
  Future<String?> _applyNetworkProperties(
      String url, PlaybackVariant variant) async {
    final info = await detectSystemProxyCached();
    // noProxy/minimalHeaders 形态与 Dart 直连探测同路：探针能通
    // 而 mpv 403 时，先排除代理出口不同（注册表代理与 TUN/直连
    // 出口 IP 不一致，CDN 按出口判定 403）这一最常见差异。
    // 代理只喂海外 CDN：国内 CDN（抖音/B站/腾讯等）走系统代理
    // 出口会被拒/绕远——抖音 v0.20.2 直连可播、加系统代理后
    // 回归的头号嫌疑。国内主机永远直连，恢复已验证路径。
    // 与探针共用同一出口决策（playbackProxyUrl）：探针结论
    // 才与 mpv 实际出口对得上（缺陷 8）。
    final proxyUrl =
        playbackProxyUrl(url: url, variant: variant, proxy: info);
    final useProxy = proxyUrl != null;
    lastProxyUsed = useProxy;
    lastProxyDescription = describePlaybackProxy(info, used: useProxy);
    final platform = player.platform;
    if (platform is NativePlayer) {
      for (final e
          in playbackNetworkProperties(proxy: proxyUrl).entries) {
        try {
          await platform.setProperty(e.key, e.value);
        } catch (_) {}
      }
    }
    return proxyUrl;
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
        // 解包失败不把 null 缓存终身：下次 open 重试。
        if (caPath == null) _caPathFuture = null;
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

  /// 每次 open 按直播/点播写 hls-bitrate/cache/demuxer
  /// 属性：直播开 20 秒缓冲保护，点播写回 mpv 默认，
  /// 见 livePlaybackProperties 注释。
  Future<void> _applyLiveProperties(_OpenRequest request) async {
    final platform = player.platform;
    if (platform is! NativePlayer) return;
    final props = livePlaybackProperties(
        isLive: request.isLive);
    for (final e in props.entries) {
      try {
        await platform.setProperty(e.key, e.value);
      } catch (_) {}
    }
  }

  static Future<String?> _ensureMpvCacheDir() async {
    try {
      final support = await AppData.support();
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
      await platform.setProperty(
          'user-agent', split.userAgent ?? defaultPlaybackUserAgent);
      await platform.setProperty('referrer', split.referrer ?? '');
    } catch (_) {
      // 属性写入失败不拖垮播放：http-header-fields 里已不含这两项，
      // 最坏退化为无 UA/Referer，由错误诊断如实呈现。
    }
  }


  /// audio-file 预置写入/回读诊断（复制诊断用，不含完整地址）。
  String lastAudioPresetDiagnostic = '';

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
    final u = audioUrl.trim();
    // 每次 open 无条件 clr：_audioFilesPresetActive 是本地
    // 记账，上一代次迟到写入/恢复重开都可能让它与 mpv
    // 表不一致；表里残留旧地址会在新文件加载时被 mpv
    // 重新挂上，正是串台来源之一。clr 无副作用。
    try {
      // 用 change-list 命令清表 + append 原始地址。mpv 手册
      // List Options：列表选项运行时用 change-list 改，
      // append 接受单个未转义元素（分隔符不解析、原样
      // 入表）；audio-file/audio-files-append 是 CLI/配置
      // 别名，不是可写属性形态。
      // 旧做法 setProperty('audio-files', '%<字节长>%<url>')
      // 把命令行/子选项的长度前缀转义用到了属性接口上，
      // mpv 属性写入不走那层解析，整串被当文件名存入
      // （回读 contains 仍命中、误报 preset ok），初始
      // 播放靠 audio-add 阶梯挂上真音轨，解码错误自动
      // 恢复重开时 mpv 真去打开 '%41%http://127.0.0.1…'
      // 报 Invalid argument / Can not open external file，
      // 恢复必败（2026-12-15 Windows 真机日志）。
      for (final cmd in audioFilesPresetCommands(u)) {
        await platform.command(cmd);
      }
      if (u.isEmpty) {
        lastAudioPresetDiagnostic = 'audio-files cleared';
        return false;
      }
      // 回读验证预置真的写进去了（写失败被 catch 吞掉时
      // 不能假装预置成功，须落到 audio-add 阶梯）。
      try {
        final back = await platform.getProperty('audio-files');
        // 含原地址且不是 %<长度>% 前缀的坏文件名形态才算
        // 预置成功（旧 bug 回读 contains 命中却存的是坏名）。
        final ok = back.contains(u) &&
            !RegExp(r'%\d+%' + RegExp.escape(u)).hasMatch(back);
        lastAudioPresetDiagnostic =
            ok ? 'audio-files preset ok' : 'audio-files preset readback mismatch';
        return ok;
      } catch (_) {
        lastAudioPresetDiagnostic = 'audio-files preset readback unavailable';
        return true;
      }
    } catch (e) {
      lastAudioPresetDiagnostic = 'audio-files preset write failed';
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
  /// mpv 原始轨表（track-list JSON）：media_kit 的 Tracks
  /// 解析丢弃 external/external-filename，预置音轨在它眼里
  /// 与内部轨无异——旧清轨只认标题 external-audio，预置
  /// 挂上的旧声音因此清不掉（2026-12-19 B站画面配外来
  /// 声音）。身份判定必须读原始轨表。
  Future<List<ExternalAudioTrackInfo>> _externalAudioTracks() async {
    final platform = player.platform;
    if (platform is! NativePlayer) return const [];
    try {
      final json = await platform.getProperty('track-list');
      final fromJson = externalAudioTracksFromTrackListJson(json);
      if (fromJson.isNotEmpty) return fromJson;
    } catch (_) {}
    // 原始轨表读不到时退回标题判定（audio-add 轨）。
    return [
      for (final t in player.state.tracks.audio)
        if (t.title != null && t.title!.startsWith('external-audio'))
          ExternalAudioTrackInfo(id: t.id, title: t.title, filename: ''),
    ];
  }

  /// 摘掉全部外挂音轨并 aid 复位 auto（内部轨自动选中）。
  /// 返回摘掉的轨 id（诊断用）。[keepFilename] 非空时保留
  /// 该地址的外挂轨（本代次期望音轨），只摘别人的。
  Future<List<String>> _clearExternalAudioTracks(
      {String keepFilename = ''}) async {
    final platform = player.platform;
    if (platform is! NativePlayer) return const [];
    final removed = <String>[];
    try {
      for (final t in await _externalAudioTracks()) {
        if (keepFilename.isNotEmpty &&
            externalFilenameMatches(t.filename, keepFilename)) {
          continue;
        }
        try {
          await platform.command(['audio-remove', t.id]);
          removed.add(t.id);
        } catch (_) {}
      }
      await platform.setProperty('aid', 'auto');
    } catch (_) {}
    return removed;
  }

  /// 合一流守卫：文件加载窗口内反复摘外挂轨，直到轨表
  /// 确认无 external 音轨或超时。旧 audio-add/audio-files
  /// 迟到落地都在这个窗口内被截住。
  Future<List<String>> _guardMuxedAudio(int gen) async {
    final removed = <String>[];
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (true) {
      if (gen != _openGen) break;
      removed.addAll(await _clearExternalAudioTracks());
      final left = await _externalAudioTracks();
      if (left.isEmpty) break;
      if (DateTime.now().isAfter(deadline)) break;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    return removed;
  }

  Future<bool> _attachExternalAudio(String audioUrl, int gen,
      {bool preset = false}) async {
    // 成功只认本代次期望音轨：轨表里有任意真实音轨不算
    // （那可能是上一频道的残留，正是串台形态）。预置轨
    // 按 external-filename 认地址，audio-add 轨按本代次
    // 唯一标题认。
    Future<bool> audioPresent() async {
      for (final t in await _externalAudioTracks()) {
        if (externalFilenameMatches(t.filename, audioUrl) ||
            t.title == 'external-audio-$gen') {
          return true;
        }
      }
      return false;
    }
    bool videoLoaded() =>
        hasRealTrackId(player.state.tracks.video.map((t) => t.id)) ||
        player.state.duration > Duration.zero ||
        player.state.position > Duration.zero;
    // audio-files 预置成功时音轨随画面一并加载：先等真实
    // 音轨出现（与画面加载同一窗口），出现即成功，不再发
    // audio-add 命令；没出现才落到下面的命令阶梯。
    if (preset) {
      final presetDeadline = DateTime.now().add(const Duration(seconds: 8));
      while (DateTime.now().isBefore(presetDeadline)) {
        if (gen != _openGen) return false;
        if (await audioPresent()) {
          await _clearExternalAudioTracks(keepFilename: audioUrl);
          lastAudioAttachDiagnostic = '';
          return true;
        }
        if (videoLoaded()) break;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      if (await audioPresent()) {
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
    if (!loaded) {
      // 画面文件还没加载就发 audio-add，mpv 必拒且错误会
      // 污染状态区（真机 YouTube 卡住时 audio-add 报错刷屏）。
      // 如实报画面未加载，交给上层备选链，不发注定失败的命令。
      lastAudioAttachDiagnostic = formatAudioAttachDiagnostic(
        videoLoaded: false,
        attachRejected: false,
        attempts: 0,
        mpvLog: formatMpvLogDiagnostic(_recentLogs),
      );
      return false;
    }
    // 挂载前先摘别人的外挂轨：残留轨在场时 aid 可能仍指
    // 着它，新轨挂上也不出声/串声。
    final foreign = await _clearExternalAudioTracks(keepFilename: audioUrl);
    lastAudioIdentityDiagnostic =
        'gen=$gen pair foreignRemoved=${foreign.join(',')}';
    var rejected = false;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (gen != _openGen) return false;
      if (await audioPresent()) {
        lastAudioAttachDiagnostic = '';
        return true;
      }
      try {
        await player.setAudioTrack(
          AudioTrack.uri(audioUrl, title: 'external-audio-$gen'),
        );
      } catch (_) {
        rejected = true;
        // mpv 拒绝时下面轨列表验证会判失败，走重试/如实返回
      }
      if (gen != _openGen) {
        // audio-add 迟到落地到新频道文件上：只摘本代次这条
        // （按唯一标题），不误伤新代次自己的音轨；新代次
        // 合一流守卫/期望轨校验还会再兜一层。
        final platform = player.platform;
        if (platform is NativePlayer) {
          for (final t in await _externalAudioTracks()) {
            if (t.title == 'external-audio-$gen') {
              try {
                await platform.command(['audio-remove', t.id]);
              } catch (_) {}
            }
          }
        }
        return false;
      }
      final deadline = DateTime.now().add(const Duration(seconds: 4));
      while (DateTime.now().isBefore(deadline)) {
        if (gen != _openGen) return false;
        if (await audioPresent()) {
          lastAudioAttachDiagnostic = '';
          return true;
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    final ok = await audioPresent();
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

  /// 切台/新解析时停旧画面并作废在途 open/挂轨代次：
  /// 否则新频道探测/打开慢时旧画面（B站）还挂在屏上，
  /// 看起来像点了 Facebook 却播 B站（2026-12-19 真机）。
  Future<void> stop() async {
    _openGen++;
    _userPaused = true;
    try {
      await player.stop();
    } catch (_) {}
    // 清 audio-files 表：否则下一次 loadfile（恢复/备选）
    // 会把上一频道外挂地址重新挂上。
    try {
      await _applyAudioFilesProperty('');
    } catch (_) {}
  }

  Future<void> play() {
    _userPaused = false;
    return player.play();
  }

  Future<void> pause() {
    // 用户主动暂停不是卡顿：看门狗在此期间不重连。
    _userPaused = true;
    return player.pause();
  }

  void _armStallTimer() {
    _stallTimer?.cancel();
    if (!_stallWatchdogEnabled) return;
    _stallTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      _onStallSample();
    });
  }

  bool get _lastOpenIsNetworkStream {
    final scheme =
        Uri.tryParse(_lastOpenRequest?.url ?? '')?.scheme.toLowerCase() ?? '';
    return scheme == 'http' ||
        scheme == 'https' ||
        scheme == 'rtmp' ||
        scheme == 'rtsp';
  }

  /// 采样一次播放状态喂看门狗，并执行其决策（重连/放弃）。
  void _onStallSample({String? error, bool ended = false}) {
    if (_disposed ||
        !_stallWatchdogEnabled ||
        _stallRecoveryInFlight ||
        _audioRecoveryInFlight) {
      // VOD 断流恢复进行中：直播采样不得把恢复进度文案清掉
      // （旧逻辑恢复文案只能闪现约 1 秒，状态区只剩 UI 侧
      // 挂着不消失的 _audioWarning）。
      return;
    }
    if (_lastOpenRequest == null) return;
    final state = player.state;
    final decision = _stallWatchdog.onSample(StallSample(
      now: _clock.elapsed,
      position: state.position,
      playing: state.playing && !_userPaused,
      userPaused: _userPaused,
      buffering: state.buffering,
      // 只守直播：点播卡顿重开会丢进度，归 UI 回退阶梯；
      // 本地文件不重连。直播判定看 open 时的显式标记/直链
      // 形态，不能只看时长——YouTube 直播 DVR 窗口时长有限，
      // 只看时长会误入点播 seek 恢复（2026-12-16 真机）。
      isLive: ((_lastOpenRequest?.isLive ?? false) ||
              isLiveDuration(state.duration)) &&
          _lastOpenIsNetworkStream,
      error: error,
      ended: ended,
    ));
    switch (decision.kind) {
      case StallActionKind.none:
        // 重连后位置重新推进 = 已恢复，如实报一次；
        // 健康持续够久计数清零后状态自动消失。
        if (stallStatus.isNotEmpty &&
            !_stallWatchdog.awaitingRecovery &&
            !_stallWatchdog.gaveUp) {
          _setStallStatus(_stallWatchdog.attempts == 0
              ? ''
              : S.tr('直播流已恢复播放（自动重连 {n} 次）',
                  {'n': '${_stallWatchdog.attempts}'}));
        }
      case StallActionKind.reopen:
        _setStallStatus(formatStallStatus(decision,
            maxAttempts: _stallWatchdog.maxAttempts));
        unawaited(_runStallReopen(decision));
      case StallActionKind.giveUp:
        _setStallStatus(formatStallStatus(decision,
            maxAttempts: _stallWatchdog.maxAttempts));
    }
  }

  Future<void> _runStallReopen(StallDecision decision) async {
    final request = _lastOpenRequest;
    if (request == null || _stallRecoveryInFlight) return;
    _stallRecoveryInFlight = true;
    try {
      // 退避等待期间用户切台/暂停/退出则作废本次重连。
      await Future<void>.delayed(decision.delay);
      if (_disposed ||
          _userPaused ||
          !identical(_lastOpenRequest, request)) {
        return;
      }
      // 卡顿重连重开直播边缘（不 seek 回旧位置：直播
      // 边缘才是可播点，旧位置分片已过期）。
      _setStallStatus(S.tr('直播流中断，正在重新连接同一频道（第 {n}/{m} 次）…', {
        'n': '${decision.attempt}',
        'm': '${_stallWatchdog.maxAttempts}',
      }));
      await _openInternal(request);
      await player.play();
    } catch (e) {
      // 重开本身抛错也如实呈现；下一轮采样/报错会按
      // 退避与次数上限决定是否再试，不在这里死循环。
      if (!_disposed && identical(_lastOpenRequest, request)) {
        _setStallStatus(S.tr('直播流自动重连失败（第 {n}/{m} 次）：{e}', {
          'n': '${decision.attempt}',
          'm': '${_stallWatchdog.maxAttempts}',
          'e': '$e',
        }));
      }
    } finally {
      _stallRecoveryInFlight = false;
    }
  }

  void _maybeRecoverVodInterruption(String error) {
    final request = _lastOpenRequest;
    if (request == null || _disposed || _userPaused) return;
    // 直播断流归看门狗重开直播边缘，绝不 seek 回旧位置。
    if (request.isLive) return;
    final position = player.state.position;
    if (!shouldRecoverVodInterruption(
      error: error,
      hasExternalAudio: request.audioUrl.isNotEmpty,
      // 合一流点播同样 reopen+seek 恢复（真机 2026-12-15：
      // YouTube 360 合一流与抖音合一 MP4 直连都在约 66 秒
      // 报 Error decoding audio，旧逻辑只守外挂音轨，状态区
      // 却显示「正在自动恢复」——假恢复）。直播时长未知
      // 不走这条（直播看门狗守），本地文件重开无害。
      // X HLS 点播约 100 秒 tcp ffurl_read 断流同理：旧逻辑
      // 只挂失败横幅、无人重开，整集报废。
      isVod: !request.isLive && !isLiveDuration(player.state.duration),
      position: position,
      recoveries: _audioDecodeRecoveries,
      lastRecoveryPosition: _lastAudioRecoveryPosition,
      inFlight: _audioRecoveryInFlight,
    )) {
      return;
    }
    _startVodRecovery(request, position,
        reason: isAudioDecodeError(error) ? 'audio-decode' : 'network-read');
  }

  /// 流提前 EOF（completed 但位置远未到总时长）时由 UI
  /// 调用：当断流同集重开 seek 回原位，而不是连播跳下一
  /// 集（真机 2026-12-15：B站第一集播约 8 分钟未播完
  /// 自动跳第二集）。返回是否已发起恢复。
  bool recoverPrematureEnd() {
    final request = _lastOpenRequest;
    if (request == null || _disposed || _userPaused) return false;
    if (request.isLive) return false; // 直播 EOF 归看门狗
    final position = player.state.position;
    if (_audioRecoveryInFlight ||
        _audioDecodeRecoveries >= 3 ||
        position < const Duration(seconds: 5) ||
        (_audioDecodeRecoveries > 0 &&
            position <
                _lastAudioRecoveryPosition + const Duration(seconds: 20))) {
      return false;
    }
    _startVodRecovery(request, position, reason: 'premature-eof');
    return true;
  }

  void _startVodRecovery(_OpenRequest request, Duration position,
      {required String reason}) {
    _audioDecodeRecoveries++;
    _lastAudioRecoveryPosition = position;
    _audioRecoveryInFlight = true;
    _setStallStatus(S.tr('播放中断（{r}），正在从 {t} 处自动恢复（第 {n}/3 次）…', {
      'r': reason,
      't': formatPlaybackTime(position),
      'n': '$_audioDecodeRecoveries',
    }));
    unawaited(_runAudioDecodeRecovery(request, position));
  }

  Future<void> _runAudioDecodeRecovery(
      _OpenRequest request, Duration position) async {
    try {
      final audioOk = await _openInternal(request);
      if (_disposed ||
          _userPaused ||
          !identical(_lastOpenRequest, request)) {
        return;
      }
      // 重开后等文件真正加载（时长/真实轨出现）再 seek：
      // 单流时 _openInternal 在 loadlist 后立即返回，seek
      // 发太早会被 mpv 丢弃，恢复后从头播（旧逻辑缺陷）。
      final loadDeadline = DateTime.now().add(const Duration(seconds: 8));
      while (DateTime.now().isBefore(loadDeadline)) {
        if (_disposed || !identical(_lastOpenRequest, request)) return;
        if (player.state.duration > Duration.zero ||
            hasRealTrackId(player.state.tracks.video.map((t) => t.id)) ||
            hasRealTrackId(player.state.tracks.audio.map((t) => t.id))) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      // seek 回出错位置（留 2 秒余量避开坏帧），继续播。
      final target = position > const Duration(seconds: 2)
          ? position - const Duration(seconds: 2)
          : Duration.zero;
      await player.seek(target);
      await player.play();
      // 验证位置真推进才报恢复；推进后清状态，不挂文案。
      final verifyDeadline = DateTime.now().add(const Duration(seconds: 6));
      var advanced = false;
      while (DateTime.now().isBefore(verifyDeadline)) {
        if (_disposed || !identical(_lastOpenRequest, request)) return;
        if (player.state.position > target + const Duration(seconds: 1)) {
          advanced = true;
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      if (advanced && (audioOk || request.audioUrl.isEmpty)) {
        _setStallStatus('');
      } else if (!audioOk && request.audioUrl.isNotEmpty) {
        _setStallStatus(S.tr('播放已恢复画面，但声音轨没有挂上，可能只有画面'));
      } else {
        _setStallStatus(S.tr('自动恢复后位置没有继续推进，请手动重播或切换频道'));
      }
    } catch (e) {
      if (!_disposed && identical(_lastOpenRequest, request)) {
        _setStallStatus(S.tr('自动恢复失败：{e}', {'e': '$e'}));
      }
    } finally {
      _audioRecoveryInFlight = false;
    }
  }

  /// 当前实际解码方式（mpv hwdec-current 回读）：硬解
  /// 实际落点（如 d3d11va）或 'no'（软解）；读不到返回 ''。
  /// 显示请求值会误导（auto-safe 落点未知），必须回读。
  Future<String> hwdecCurrent() async {
    final platform = player.platform;
    if (platform is! NativePlayer) return '';
    try {
      return await platform.getProperty('hwdec-current');
    } catch (_) {
      return '';
    }
  }

  /// 真实音轨/字幕轨列表（滤掉 auto/no 占位），UI 选择用。
  List<AudioTrack> get audioTracks => player.state.tracks.audio
      .where((t) => t.id != 'auto' && t.id != 'no')
      .toList();
  List<SubtitleTrack> get subtitleTracks => player.state.tracks.subtitle
      .where((t) => t.id != 'auto' && t.id != 'no')
      .toList();
  String get currentAudioTrackId => player.state.track.audio.id;
  String get currentSubtitleTrackId => player.state.track.subtitle.id;

  Future<void> selectAudioTrack(AudioTrack track) =>
      player.setAudioTrack(track);
  Future<void> selectSubtitleTrack(SubtitleTrack track) =>
      player.setSubtitleTrack(track);
  Future<void> disableSubtitles() =>
      player.setSubtitleTrack(SubtitleTrack.no());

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
  Stream<int?> get widthStream => player.stream.width;
  Stream<int?> get heightStream => player.stream.height;
  int? get videoWidth => player.state.width;
  int? get videoHeight => player.state.height;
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
    _disposed = true;
    _stallTimer?.cancel();
    _errorSub?.cancel();
    _completedSub?.cancel();
    _logSub?.cancel();
    _stallStatusCtrl.close();
    player.dispose();
  }
}

/// 轨列表里是否有真实轨（纯函数）：media_kit 默认 Tracks
/// 含 auto/no 占位轨，不能把占位当挂载/加载成功证据。
/// 切台是否销毁旧播放器句柄重建（纯函数）：用户切台/
/// 新解析选台必须重建（旧外挂音轨随句柄消失，串台
/// 物理不可能）；同频道恢复阶梯（keepRecovery）复用。
bool shouldRecreatePlayerOnSelect({required bool keepRecovery}) =>
    !keepRecovery;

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

/// 播放直链是否直播形态（纯函数，播放器侧兜底判定）：
/// YouTube 直播清单主机、.flv、rtmp/rtsp。UI 显式标记
/// 为主，此判定覆盖旧快照/直链粘贴。
bool isLivePlaybackUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return false;
  if (const {'rtmp', 'rtmps', 'rtsp', 'udp', 'rtp'}
      .contains(uri.scheme.toLowerCase())) {
    return true;
  }
  final path = uri.path.toLowerCase();
  return uri.host.toLowerCase() == 'manifest.googlevideo.com' ||
      path.contains('/api/manifest/') ||
      path.endsWith('.flv') ||
      path.contains('/live/');
}

/// 直播缓冲保护目标（秒）：预读缓存带跑满 20 秒，边缓冲
/// 边播，网络抖动先吃缓冲带而不是直接卡画面。
const int liveBufferTargetSecs = 20;

/// 直播起播/卡顿回填水位（秒）：先填满 5 秒再出画/续播，
/// 避免刚恢复又立刻断。代价是起播与恢复各多等数秒、
/// 画面比直播边缘滞后约缓冲带长度——换稳定性。
const int liveBufferFillSecs = 5;

/// 直播/点播播放属性集（纯函数）。
/// 直播：缓冲保护——cache-secs/demuxer-readahead-secs
/// 拉到 20 秒预读，cache-pause-initial=yes +
/// cache-pause-wait=5 起播先填 5 秒，卡顿后同样回填
/// 5 秒再续播（mpv cache-pause 机制），播放中持续
/// 预读跑满缓冲带。
/// 与 2026-12-16 EOF 嫌疑组的区别：那次是
/// cache-pause=no + 缓存收小 + hls-bitrate 数值上限；
/// 本次 cache-pause=yes（mpv 默认）、缓存放大、
/// hls-bitrate=max 不动。仍须真机单变量验证
/// （10 分钟重连 ≤1 次），不达标整组回退。
/// 点播：全部写回 mpv 默认，防直播属性残留。
Map<String, String> livePlaybackProperties({
  required bool isLive,
  int qualityStep = 0,
}) =>
    isLive
        ? const {
            'hls-bitrate': 'max',
            'cache': 'yes',
            'cache-secs': '$liveBufferTargetSecs',
            'cache-pause': 'yes',
            'cache-pause-initial': 'yes',
            'cache-pause-wait': '$liveBufferFillSecs',
            'demuxer-readahead-secs': '$liveBufferTargetSecs',
            'demuxer-max-bytes': '${150 * 1024 * 1024}',
            'demuxer-max-back-bytes': '${50 * 1024 * 1024}',
          }
        : const {
            'hls-bitrate': 'max',
            'cache': 'yes',
            'cache-secs': '10',
            'cache-pause': 'yes',
            'cache-pause-initial': 'no',
            'cache-pause-wait': '1',
            'demuxer-readahead-secs': '1',
            'demuxer-max-bytes': '${150 * 1024 * 1024}',
            'demuxer-max-back-bytes': '${50 * 1024 * 1024}',
          };

/// 直播还没出画时的 mpv 错误处置（纯函数）：绝不走点播
/// 修复阶梯抢先重开——首播 open 可能要数秒，早期 EOF/
/// 格式错误多为旧清单分段过期或瞬时断连，mpv 自己会
/// 重连，抢开只会打断正在加载的 open 并重复同一旧清单
/// （2026-12-16 真机 gen1/gen2 双开）。清单明确已死
/// （403/410）才立即重解析；其余等看门狗超时后重解析。
enum LivePendingErrorAction { waitWatchdog, reResolveNow, notLive }

LivePendingErrorAction livePendingErrorAction({
  required bool isLive,
  required bool playbackStarted,
  required bool streamDead,
}) {
  if (!isLive || playbackStarted) return LivePendingErrorAction.notLive;
  return streamDead
      ? LivePendingErrorAction.reResolveNow
      : LivePendingErrorAction.waitWatchdog;
}

/// 同频道重复点选去重（纯函数）：上次尝试刚发起
/// （<3 秒）又点同一地址多为双击/误触，重复 open 会
/// 打断正在加载的直播清单。内部恢复重试（keepRecovery）
/// 不受限，用户隔几秒重播也不受限。
bool shouldIgnoreDuplicateSelect({
  required String url,
  required String lastUrl,
  required Duration sinceLastSelect,
  required bool keepRecovery,
}) =>
    !keepRecovery &&
    url.isNotEmpty &&
    url == lastUrl &&
    sinceLastSelect < const Duration(seconds: 3);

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
/// 是否 HLS 清单地址（纯函数）：中转兜底不适用于清单
/// （分片改写未做），逐轨门控用。
bool _isHlsUrl(String url) =>
    _isM3u8Path(url) || needsForcedHlsDemuxer(url);

bool _isM3u8Path(String url) =>
    (Uri.tryParse(url.trim())?.path.toLowerCase() ?? '').endsWith('.m3u8');

/// demuxer 属性集（纯函数）：强制形态写 hls，否则写空串复位。
/// 外挂音轨是无扩展名清单、画面本身也是 HLS 时一并强制
/// （属性是播放器级的，画面+音轨同为 HLS 才安全）；画面是
/// mp4 等非 HLS 时不强制，免得把画面探坏——那种配对的音轨
/// 清单靠 .m3u8 扩展名自探。合并产物是本地单文件，无音轨，
/// 走复位分支。
/// 单文件容器提示（纯函数）：B站 durl 等 MP4/m4s 直链探针
/// 206 正常，mpv 却报 Failed to recognize file format——
/// 多为上一频道强制 HLS 的 demuxer 残留（reset-on-next-file
/// 只在文件正常结束时恢复，失败放弃时不恢复）或无扩展名
/// 地址探测失败。按扩展名/CDN 主机显式给 mov/flv 提示，
/// 覆盖残留；HLS 判定优先，不误伤清单。
String? singleFileDemuxerHint(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || needsForcedHlsDemuxer(url) || _isM3u8Path(url)) {
    return null;
  }
  final path = uri.path.toLowerCase();
  if (path.endsWith('.flv')) return 'flv';
  if (path.endsWith('.mp4') ||
      path.endsWith('.m4s') ||
      path.endsWith('.mov') ||
      path.endsWith('.m4a')) {
    return 'mov';
  }
  final host = uri.host.toLowerCase();
  if (host.contains('bilivideo') || host.startsWith('upos-')) return 'mov';
  // 抖音 play 地址无扩展名（/aweme/v1/play/?video_id=…，
  // 探针 MP4 206、mpv format unrecognized 同形态）。
  if (host.contains('snssdk') ||
      host.contains('douyinvod') ||
      host.contains('bytevod') ||
      path.contains('/aweme/v1/play')) {
    return 'mov';
  }
  return null;
}

Map<String, String> playbackDemuxerProperties(String url,
    {bool previouslyForced = false, String audioUrl = ''}) {
  final force = needsForcedHlsDemuxer(url) ||
      (audioUrl.isNotEmpty &&
          needsForcedHlsDemuxer(audioUrl) &&
          (_isM3u8Path(url) || needsForcedHlsDemuxer(url)));
  // 外挂音轨是 HLS 清单时不给画面容器提示：属性播放器级，
  // 强制 mov 会探坏音轨清单。
  final hint = (force ||
          (audioUrl.isNotEmpty &&
              (needsForcedHlsDemuxer(audioUrl) || _isM3u8Path(audioUrl))))
      ? null
      : singleFileDemuxerHint(url);
  if (hint != null) {
    return {
      'demuxer-lavf-format': hint,
      'reset-on-next-file': 'demuxer-lavf-format',
    };
  }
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

/// audio-files 预置命令序列（纯函数）：先 clr 清掉上一
/// 频道的外挂音轨，再 append 本次地址。append 是单元素
/// 未转义追加（mpv 手册 List Options），地址里的逗号/
/// 分号/冒号都原样入表，绝不能再加 %<字节长>% 长度
/// 前缀——那是命令行子选项转义，属性/命令接口不解析，
/// 整串会被当文件名（2026-12-15 真机恢复重开失败）。
/// 空地址只清表。
List<List<String>> audioFilesPresetCommands(String audioUrl) {
  final u = audioUrl.trim();
  return [
    ['change-list', 'audio-files', 'clr'],
    if (u.isNotEmpty) ['change-list', 'audio-files', 'append', u],
  ];
}

/// 是否外挂音轨类错误（纯函数）：已在播时这类错误只说明
/// 外挂文件没打开，不能把「正在播放」覆盖成「播放失败」。
/// 外挂音轨 id 列表（纯函数）：uri 轨或本播放器挂的
/// external-audio 标题轨。切到合一流（B站 durl 等）时
/// 必须 audio-remove 这些轨并 aid=auto，否则上一频道
/// （YouTube）外挂声音会残留同播：画面已切、声音没切
/// （2026-12-19 真机）。内部轨 id 为正数小整数且非 uri。
List<String> externalAudioTrackIds(
    Iterable<({String id, String? title, bool uri})> tracks) {
  return [
    for (final t in tracks)
      if ((t.uri || t.title == 'external-audio') &&
          t.id != 'auto' &&
          t.id != 'no')
        t.id,
  ];
}

/// 原始轨表里的外挂音轨身份（纯数据）。
class ExternalAudioTrackInfo {
  const ExternalAudioTrackInfo(
      {required this.id, this.title, required this.filename});
  final String id;
  final String? title;
  final String filename;
}

/// 从 mpv track-list JSON 提取 external 音轨（纯函数）。
/// media_kit Tracks 丢弃 external 标记，只能读原始表：
/// type=audio 且 external=true 的条目，带 external-filename
/// 作身份。JSON 畸形/非数组返回空，不抛错。
List<ExternalAudioTrackInfo> externalAudioTracksFromTrackListJson(
    String json) {
  try {
    final decoded = jsonDecode(json);
    if (decoded is! List) return const [];
    return [
      for (final e in decoded)
        if (e is Map &&
            e['type'] == 'audio' &&
            e['external'] == true &&
            e['id'] != null)
          ExternalAudioTrackInfo(
            id: '${e['id']}',
            title: e['title']?.toString(),
            filename: e['external-filename']?.toString() ?? '',
          ),
    ];
  } catch (_) {
    return const [];
  }
}

/// external-filename 是否就是期望地址（纯函数）：mpv 可能
/// 对地址做轻微规范化，精确相等或路径尾段（代理 token）
/// 相同即认；空文件名不认（身份不明不能当成功证据）。
bool externalFilenameMatches(String filename, String expected) {
  final f = filename.trim();
  final e = expected.trim();
  if (f.isEmpty || e.isEmpty) return false;
  if (f == e) return true;
  final fp = Uri.tryParse(f)?.path ?? '';
  final ep = Uri.tryParse(e)?.path ?? '';
  return ep.length > 8 && fp == ep;
}

bool isExternalAudioError(String error) {
  final e = error.toLowerCase();
  return e.contains('can not open external file') ||
      e.contains('cannot open external file') ||
      e.contains('audio-add') ||
      e.contains('external-audio') ||
      isEmptyExternalFileError(error);
}

/// 是否空外部文件名错误（纯函数）：旧清表写法
/// setProperty('audio-files','') 被 mpv 当一个空文件名
/// 元素打开，报 Cannot open file '': Invalid argument /
/// Failed to open .（2026-12-15 抖音真机：播放正常却
/// 报播放失败）。这类错误不代表声音有问题，UI 连声音
/// 警告都不该报。清表已改 change-list clr 不再产生
/// 空元素，此判定作残留/旧状态兜底。
bool isEmptyExternalFileError(String error) {
  final e = error.trim().toLowerCase();
  return e.contains("cannot open file ''") ||
      e.contains('cannot open file ""') ||
      e == 'failed to open .' ||
      e == 'failed to open' ||
      e.contains('can not open external file .') ||
      e.contains('cannot open external file .');
}

/// 是否音频解码错误（纯函数）：合流音轨中途截断/坏帧时
/// mpv 报 Error decoding audio，画面通常还在播。
bool isAudioDecodeError(String error) {
  final e = error.toLowerCase();
  return e.contains('error decoding audio') ||
      e.contains('decoding audio') ||
      e.contains('audio decoder');
}

/// 点播音频解码错误是否自动恢复（纯函数）：守已播起来的
/// 点播（外挂音轨合流与合一流都算，reopen+seek 同路）；
/// 直播（时长未知）不走这条。次数封顶 3，两次恢复间
/// 位置须真实推进 ≥20 秒（同一坏点反复出错不死循环）。
/// 无解析器 UA 时喂 mpv 的默认 UA：字面量 'mpv' 本身是
/// 许多 CDN/WAF 的拒绝信号（探针通、播放器打不开的差异
/// 之一），改用通用浏览器形态。
const String defaultPlaybackUserAgent =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36';

/// 是否中途网络读断流错误（纯函数）：HLS 分段/渐进 MP4
/// 连接被掐时 mpv/ffmpeg 报 tcp ffurl_read / connection
/// reset 等，点播应同位置重开续播而非整集报废。
bool isNetworkReadError(String error) {
  final e = error.toLowerCase();
  return e.contains('ffurl_read') ||
      e.contains('connection reset') ||
      e.contains('connection aborted') ||
      e.contains('connection terminated') ||
      e.contains('broken pipe') ||
      e.contains('network is unreachable') ||
      (e.contains('tcp:') && e.contains('returned'));
}

/// 点播中途中断（音频解码错误/网络读断流）是否自动恢复。
bool shouldRecoverVodInterruption({
  required String error,
  required bool hasExternalAudio,
  bool isVod = false,
  required Duration position,
  required int recoveries,
  required Duration lastRecoveryPosition,
  required bool inFlight,
}) {
  if ((!isAudioDecodeError(error) && !isNetworkReadError(error)) ||
      (!hasExternalAudio && !isVod) ||
      inFlight) {
    return false;
  }
  if (position < const Duration(seconds: 5)) return false;
  if (recoveries >= 3) return false;
  if (recoveries > 0 &&
      position < lastRecoveryPosition + const Duration(seconds: 20)) {
    return false;
  }
  return true;
}

/// 旧名保留（既有测试/调用方）。
bool shouldRecoverAudioDecode({
  required String error,
  required bool hasExternalAudio,
  bool isVod = false,
  required Duration position,
  required int recoveries,
  required Duration lastRecoveryPosition,
  required bool inFlight,
}) =>
    shouldRecoverVodInterruption(
      error: error,
      hasExternalAudio: hasExternalAudio,
      isVod: isVod,
      position: position,
      recoveries: recoveries,
      lastRecoveryPosition: lastRecoveryPosition,
      inFlight: inFlight,
    );

/// completed 事件处置（纯函数）：位置接近总时长才算真
/// 播完可连播；远未到结尾是流提前 EOF（断流），应同集
/// 恢复而不是跳下一集；时长未知（直播）忽略。
enum CompletedDecision { advance, recoverPrematureEnd, ignore }

CompletedDecision completedDecision({
  required Duration position,
  required Duration duration,
}) {
  if (duration <= Duration.zero) return CompletedDecision.ignore;
  // 容差：结尾 3 秒内或已播 98% 以上算真播完（容器时长
  // 与最后一帧常差一两秒）。
  if (position >= duration - const Duration(seconds: 3) ||
      position.inMilliseconds >= duration.inMilliseconds * 0.98) {
    return CompletedDecision.advance;
  }
  if (position < const Duration(seconds: 5)) {
    return CompletedDecision.ignore;
  }
  return CompletedDecision.recoverPrematureEnd;
}

/// 瞬时解码警告是否应清除（纯函数）：位置越过出错点
/// 足够远说明播放已继续推进，警告不得挂着不消失
/// （真机：抖音恢复后播 19 分钟状态区仍挂「正在自动
/// 恢复」）。errorPosition 为 null 表示非瞬时警告不清。
bool shouldClearTransientAudioWarning({
  required Duration? errorPosition,
  required Duration position,
}) =>
    errorPosition != null &&
    position > errorPosition + const Duration(seconds: 20);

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

/// isTlsCertError 定义在 playback_probe.dart（与修复阶梯
/// 分类器同一窄判定），此处经 export 转出。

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

/// 缓冲是否在增长（纯函数）：看门狗只认增长不认水位——
/// buffered/pct 卡在非零水位不动说明连接已死，旧判定
/// 把它当「在推进」永不降级（P1）。
bool bufferingGrew({
  required Duration prevBuffered,
  required Duration buffered,
  required double prevPct,
  required double pct,
}) =>
    buffered > prevBuffered + const Duration(milliseconds: 250) ||
    pct > prevPct + 0.5;

/// 失败横幅是否应清除（纯函数）：位置真实推进即清，
/// 不看 awaiting/advanced 等其它标志——横幅挂着而画面
/// 在播是最误导的状态（P1）。
bool shouldClearFailureBanner({
  required bool bannerShown,
  required Duration prevPosition,
  required Duration position,
}) =>
    bannerShown &&
    position > prevPosition + const Duration(milliseconds: 250);

/// 播放看门狗回退阶段：出画失败时依次降级，绝不无限转圈。
enum PlaybackFallbackStage {
  /// 原始流（首选清晰度）。
  primary,

  /// 限高重解析（低清晰度配对/合成流）。
  lowerQuality,

  /// 直播清单过期：重解析源链接拿新清单（直播专用，
  /// 排在转交解析服务之前——旧清单 EOF 时后端无意义）。
  liveReResolve,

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
  bool openInFlight = false,
  bool isLive = false,
  bool liveReResolveAvailable = false,
  Duration timeout = const Duration(seconds: 10),
  Duration buffered = Duration.zero,
  double bufferingPct = 0,
}) {
  if (positionAdvanced) return null;
  // 本次尝试的 probe/open/音轨挂载还在进行中（挂载等待
  // 上限 16 秒 > 看门狗 10 秒）：不抢先降级。真机
  // 2026-12-15：1080 合流 open 未返回就被看门狗限高
  // 重解析降到 360p，尝试结果/失败原因全丢、诊断只剩
  // 两次 probe。等尝试出结论（open 返回）再判定，届时
  // elapsed 已超限、位置仍没推进会立即回退，不无限等。
  if (openInFlight) return null;
  // 缓冲在真实推进（已缓冲位置/百分比增长）说明连接活着，
  // 只是慢：不打断、不降级，给它时间（慢源误杀教训）。
  if (bufferingProgress) return null;
  // 直播 20 秒缓冲保护：cache-pause 先填 5 秒才出画，
  // open 本身约 6 秒，10 秒看门狗会在缓冲 92% 时误杀
  // 转重解析（真机 2026-12-16，出口 bot-check 后必死）。
  // 直播超时放宽到 25 秒；缓冲已达高水位（>=3 秒或
  // >=50%）说明连接活着、只差填满，再延长到 45 秒封顶，
  // 不无限等（水位卡死 45 秒后仍回退）。
  var effectiveTimeout = timeout;
  if (isLive && effectiveTimeout < const Duration(seconds: 25)) {
    effectiveTimeout = const Duration(seconds: 25);
  }
  if (isLive &&
      (buffered >= const Duration(seconds: 3) || bufferingPct >= 50) &&
      effectiveTimeout < const Duration(seconds: 45)) {
    effectiveTimeout = const Duration(seconds: 45);
  }
  if (elapsed < effectiveTimeout) return null;
  switch (stage) {
    case PlaybackFallbackStage.primary:
      if (isLive && liveReResolveAvailable) {
        return PlaybackFallbackStage.liveReResolve;
      }
      if (canLowerQuality) return PlaybackFallbackStage.lowerQuality;
      if (backendConfigured) return PlaybackFallbackStage.backend;
      return PlaybackFallbackStage.giveUp;
    case PlaybackFallbackStage.lowerQuality:
    case PlaybackFallbackStage.liveReResolve:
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
      // ffmpeg http 重连补全：mpv 内部默认只有
      // reconnect=1,reconnect_delay_max=7，HLS 分段
      // （streamed）与 RST/TLS 层断连无人续传——X HLS
      // 中途 tcp ffurl_read、渐进 MP4 长连接被掐后错位
      // 字节进解码器报 Error decoding audio 都与此相关
      // （2026-12-15 四平台约 66 秒同症，根因未完全定性，
      // 此项为高概率修复、须真机单变量验证）。显式写全
      // 四项避免设置 stream-lavf-o 顶掉内部默认。
      // 不加 reconnect_at_eof（正常 EOF 重试风暴），
      // 不加 reconnect_on_http_error（签名过期 403 重试无益）。
      'stream-lavf-o':
          'reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_delay_max=7',
      // 每次 open 都写：无代理时写空串复位，避免上一形态/频道
      // 的 http-proxy 残留继续生效。
      'http-proxy': proxy ?? '',
    };

/// 把日志行里的完整 URL 脱敏成 scheme://host（纯函数）：
/// 签名参数不进截图诊断。
String redactUrlsInLog(String line) => redactSecrets(
      line.replaceAllMapped(RegExp(r'https?://[^\s]+'), (m) {
        final uri = Uri.tryParse(m.group(0)!);
        if (uri == null || uri.host.isEmpty) return 'https://…';
        final port = uri.hasPort ? ':${uri.port}' : '';
        return '${uri.scheme}://${uri.host}$port/…';
      }),
    );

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

/// 一次打开请求的完整参数（看门狗同频道重开原样复用）。
class _OpenRequest {
  const _OpenRequest({
    required this.url,
    this.headers,
    this.audioUrl = '',
    this.audioHeaders,
    this.tlsVerify = true,
    this.variant = PlaybackVariant.normal,
    this.overrides = const PlaybackOptionOverrides(),
    this.isLive = false,
  });
  final String url;
  final Map<String, String>? headers;
  final String audioUrl;
  final Map<String, String>? audioHeaders;
  final bool tlsVerify;
  final PlaybackVariant variant;
  final PlaybackOptionOverrides overrides;

  /// 直播频道（UI 按 effectiveIsLive 传入，或直链形态推断）：
  /// 断流重开直播边缘、质量上限、看门狗判定都看它，
  /// 不靠时长猜（DVR 窗口时长有限）。
  final bool isLive;
}

// ————————————————————————————————————————————————
// 直播卡顿看门狗（缺陷 1，纯逻辑可单测）。
//
// IPTV 直播常见死法：源站断流/换签名后 mpv 一直缓冲、
// 位置不动，或直接报错/EOF，旧实现只能等用户手动切台
// 再切回来。本判定器只守「已出画的直播」：位置长时间
// 不推进、持续缓冲、mpv 报错、流结束，四种信号触发
// 同地址重开；退避指数增长但封顶，次数封顶后诚实放弃。
// 首次出画前不触发（归 UI 回退阶梯，避免两套恢复打架）；
// 点播/用户暂停不触发（重开丢进度/违背用户意图）。
// ————————————————————————————————————————————————

/// 卡顿触发原因。
enum StallReason {
  /// 播放位置长时间不推进。
  positionStalled,

  /// 持续缓冲状态过久且位置不推进。
  bufferingProlonged,

  /// 直播中 mpv 报错。
  playerError,

  /// 直播流结束（EOF/断流）。
  streamEnded,
}

enum StallActionKind { none, reopen, giveUp }

/// 看门狗决策：reopen 时 [delay] 为重开前退避等待，
/// [attempt] 为第几次重连（1 起）；giveUp 时 attempt
/// 为已试次数。
class StallDecision {
  const StallDecision(this.kind,
      {this.delay = Duration.zero, this.attempt = 0, this.reason});
  final StallActionKind kind;
  final Duration delay;
  final int attempt;
  final StallReason? reason;
}

/// 一次采样。[now] 为单调时钟（任意原点，只看差值）。
class StallSample {
  const StallSample({
    required this.now,
    required this.position,
    required this.playing,
    required this.buffering,
    required this.isLive,
    this.error,
    this.ended = false,
    this.userPaused = false,
  });
  final Duration now;
  final Duration position;

  /// 用户意图在播且播放器未暂停（用户暂停时传 false）。
  final bool playing;
  final bool buffering;
  final bool isLive;

  /// 用户主动暂停：与报错后 playing=false 区分，看门狗
  /// 在用户暂停时不重连，报错停播时仍要处理（P1）。
  final bool userPaused;

  /// 本次采样携带的 mpv 错误（事件型，非每秒重复传）。
  final String? error;

  /// 直播流结束事件。
  final bool ended;
}

/// 第 [attempt] 次重连的退避（纯函数）：指数增长封顶，
/// attempt 从 1 起：base, 2*base, 4*base, … ≤ cap。
Duration stallBackoffDelay(
  int attempt, {
  Duration base = const Duration(seconds: 1),
  Duration cap = const Duration(seconds: 30),
}) {
  var delay = base;
  for (var i = 1; i < attempt && delay < cap; i++) {
    delay *= 2;
  }
  return delay > cap ? cap : delay;
}

/// 看门狗状态文案（纯函数）：如实报原因与第几次/上限，
/// 放弃时明确说已试满、请手动处理，不假装还在恢复。
String formatStallStatus(StallDecision decision,
    {required int maxAttempts}) {
  final reason = switch (decision.reason) {
    StallReason.positionStalled => S.tr('画面长时间不动'),
    StallReason.bufferingProlonged => S.tr('一直缓冲不出画'),
    StallReason.playerError => S.tr('播放器报错'),
    StallReason.streamEnded => S.tr('直播流已断开'),
    null => S.tr('直播流中断'),
  };
  return switch (decision.kind) {
    StallActionKind.reopen => S.tr(
        '{r}，{s} 秒后自动重新连接同一频道（第 {n}/{m} 次）…', {
        'r': reason,
        's': '${decision.delay.inSeconds}',
        'n': '${decision.attempt}',
        'm': '$maxAttempts',
      }),
    StallActionKind.giveUp => S.tr(
        '{r}，已自动重连 {m} 次仍未恢复，请手动重播或切换频道', {
        'r': reason,
        'm': '$maxAttempts',
      }),
    StallActionKind.none => '',
  };
}

/// 直播卡顿判定器（纯逻辑）：喂 [StallSample]，得
/// [StallDecision]。执行重开（等待 delay 后同地址 open）
/// 由 StreamPlayer 负责；判定器只管何时、等多久、试几次。
class StallWatchdog {
  StallWatchdog({
    this.stallThreshold = const Duration(seconds: 8),
    this.bufferingThreshold = const Duration(seconds: 12),
    this.maxAttempts = 5,
    this.baseBackoff = const Duration(seconds: 1),
    this.maxBackoff = const Duration(seconds: 30),
    this.healthyResetAfter = const Duration(seconds: 60),
  });

  /// 位置不推进多久判卡顿。
  final Duration stallThreshold;

  /// 持续缓冲多久判卡顿（与位置不推进同时成立）。
  final Duration bufferingThreshold;

  /// 自动重连次数上限，试满诚实放弃。
  final int maxAttempts;
  final Duration baseBackoff;

  /// 退避封顶。
  final Duration maxBackoff;

  /// 恢复后持续健康播放多久才清零重连计数（防抖动源
  /// 每次推进一点就重置计数、无限重连）。
  final Duration healthyResetAfter;

  bool _established = false;
  bool _awaitingRecovery = false;
  bool _baselineReset = true;
  bool _gaveUp = false;
  int _attempts = 0;
  Duration _lastPosition = Duration.zero;
  Duration _lastAdvanceAt = Duration.zero;
  Duration? _bufferingSince;
  Duration? _healthySince;
  Duration _suppressUntil = Duration.zero;

  int get attempts => _attempts;
  bool get established => _established;
  bool get awaitingRecovery => _awaitingRecovery;
  bool get gaveUp => _gaveUp;

  /// 换频道/新打开时复位（重连计数一并清零）。
  void reset() {
    _established = false;
    _awaitingRecovery = false;
    _baselineReset = true;
    _gaveUp = false;
    _attempts = 0;
    _lastPosition = Duration.zero;
    _lastAdvanceAt = Duration.zero;
    _bufferingSince = null;
    _healthySince = null;
    _suppressUntil = Duration.zero;
  }

  StallDecision onSample(StallSample s) {
    const none = StallDecision(StallActionKind.none);
    // 点播/暂停/本地文件：不守，且刷新基线免得恢复播放
    // 瞬间被旧时间戳误判卡顿。
    // 已出画后报错/EOF 即使 playing 已变 false（mpv 报错
    // 后停播）也要触发重连；用户主动暂停除外（P1）。
    if (s.isLive &&
        !s.userPaused &&
        _established &&
        s.now >= _suppressUntil &&
        ((s.error != null && s.error!.trim().isNotEmpty) || s.ended)) {
      return _trigger(
          s.now,
          s.ended && (s.error == null || s.error!.trim().isEmpty)
              ? StallReason.streamEnded
              : StallReason.playerError);
    }
    if (!s.isLive || !s.playing) {
      _lastPosition = s.position;
      _lastAdvanceAt = s.now;
      _bufferingSince = null;
      _healthySince = null;
      return none;
    }
    // 已出画后报错/断流是事件信号，即使正处重开后建基线
    // 阶段也不能被基线采样吞掉（退避抑制期内除外）。
    if (_established && s.now >= _suppressUntil) {
      if (s.error != null && s.error!.trim().isNotEmpty) {
        return _trigger(s.now, StallReason.playerError);
      }
      if (s.ended) return _trigger(s.now, StallReason.streamEnded);
    }
    // 重开后首个采样只建基线（位置从 0 重新计），不算推进
    // 也不算卡顿；给新连接 stallThreshold 的出画宽限。
    if (_baselineReset) {
      _baselineReset = false;
      _lastPosition = s.position;
      _lastAdvanceAt = s.now;
      return none;
    }
    // 位置大幅回退（mpv 自行回到直播边缘/重连后位置重置）：
    // 重建基线，不是卡顿。
    if (s.position < _lastPosition - const Duration(seconds: 2)) {
      _lastPosition = s.position;
      _lastAdvanceAt = s.now;
      _bufferingSince = null;
      return none;
    }
    final advanced =
        s.position > _lastPosition + const Duration(milliseconds: 250);
    if (advanced) {
      _established = true;
      _awaitingRecovery = false;
      _lastPosition = s.position;
      _lastAdvanceAt = s.now;
      _bufferingSince = null;
      _healthySince ??= s.now;
      if ((_attempts > 0 || _gaveUp) &&
          s.now - _healthySince! >= healthyResetAfter) {
        _attempts = 0;
        _gaveUp = false;
      }
      return none;
    }
    _healthySince = null;
    // 首次出画前不触发：连接失败归 UI 回退阶梯处理，
    // 看门狗只守已经播起来的直播中途卡死。
    if (!_established) {
      _lastAdvanceAt = s.now;
      return none;
    }
    if (s.now < _suppressUntil) return none;
    if (s.buffering) {
      _bufferingSince ??= s.now;
      if (s.now - _bufferingSince! >= bufferingThreshold) {
        return _trigger(s.now, StallReason.bufferingProlonged);
      }
    } else {
      _bufferingSince = null;
    }
    if (s.now - _lastAdvanceAt >= stallThreshold) {
      return _trigger(s.now, StallReason.positionStalled);
    }
    return none;
  }

  StallDecision _trigger(Duration now, StallReason reason) {
    if (_attempts >= maxAttempts) {
      if (_gaveUp) return const StallDecision(StallActionKind.none);
      _gaveUp = true;
      return StallDecision(StallActionKind.giveUp,
          attempt: _attempts, reason: reason);
    }
    _attempts++;
    final delay =
        stallBackoffDelay(_attempts, base: baseBackoff, cap: maxBackoff);
    _awaitingRecovery = true;
    _baselineReset = true;
    _bufferingSince = null;
    _lastAdvanceAt = now;
    // 退避等待期内重复报错/采样不叠加触发；重开后另有
    // 基线宽限（_baselineReset + stallThreshold）。
    _suppressUntil = now + delay;
    return StallDecision(StallActionKind.reopen,
        delay: delay, attempt: _attempts, reason: reason);
  }
}
