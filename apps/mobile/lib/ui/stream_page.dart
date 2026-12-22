import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:http/http.dart' as http;
import 'package:media_kit_video/media_kit_video.dart';
import '../core/app_data.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../core/adb_bridge.dart';
import '../core/background_audio.dart';
import '../core/channel_fav.dart';
import '../core/channel_features.dart';
import '../core/hls_playlist.dart';
import '../core/hls_recorder.dart';
import '../core/license.dart';
import '../core/live_clip.dart';
import '../core/magnet_client.dart' show extractMagnetLink;
import '../core/merged_playback.dart';
import '../core/media_cache.dart';
import '../core/obs_relay.dart';
import '../core/media_save.dart';
import '../core/parse_backend.dart';
import '../core/parse_diagnostics.dart';
import '../core/channel_health.dart';
import '../core/playback_probe.dart';
import '../core/play_history.dart';
import '../core/player_layout.dart';
import '../core/desktop_fullscreen.dart';
import '../core/range_proxy.dart';
import '../core/resolved_stream_cache.dart';
import '../core/pricing.dart';
import '../core/record_schedule.dart';
import '../core/rtmp_push_guide.dart';
import '../core/save_location.dart';
import '../core/stream_download.dart';
import '../core/stream_player.dart';
import '../core/stream_resolver.dart';
import '../core/web_share_resolver.dart';
import '../core/wechat_channels_resolver.dart';
import '../core/video_trim.dart';
import '../core/watermark.dart';
import '../core/youtube_resolver.dart';
import 'about_page.dart';
import 'fullscreen_viewer.dart';
import 'image_editor_page.dart';
import 'live_push_page.dart';
import 'live_room_guide_dialog.dart';
import 'regional_presets_sheet.dart';
import 'magnet_page.dart';
import 'share_flow.dart';
import 'video_trim_page.dart';
import 'yuanbao_login_page.dart';
import '../core/l10n.dart';

/// 单窗口的两种状态：播放实时画面 / 查看刚存下的结果。
enum _MediaState { player, result }

/// 源流：内嵌开源播放器真正播放 IPTV/HLS，看着画面决定截图还是录像。
class StreamPage extends StatefulWidget {
  const StreamPage({super.key, this.initialChannel, this.initialEntry});

  /// 从首页「最近播放」直达时带入的频道：进页即播（带断点续播）。
  final StreamChannel? initialChannel;

  /// 从首页「最近播放」直达的完整记录：恢复频道列表 +
  /// 原始链接（直链过期可自动重解析）+ 断点。
  final PlayHistoryEntry? initialEntry;

  @override
  State<StreamPage> createState() => _StreamPageState();
}

class _StreamPageState extends State<StreamPage> with WidgetsBindingObserver {
  final TextEditingController _urlCtrl = TextEditingController();
  final FocusNode _urlFocus = FocusNode();
  StreamPlayer? _player;
  VideoController? _controller;
  int _playerSerial = 0; // 每次切台重建递增，诊断可证旧句柄已销毁
  HlsRecorder? _recorder;
  final LiveClipBuffer _clipBuffer = LiveClipBuffer(); // 直播切片环形缓冲
  bool _clipping = false;
  Timer? _recordLimitTimer; // 免费版录像 30 秒自动停
  Timer? _scheduleTimer; // 定时录制引擎轮询
  List<RecordSchedule> _schedules = const [];
  String? _activeScheduleId; // 正在执行的定时任务

  List<StreamChannel> _channels = const [];
  // 当前列表的原始链接：记最近播放与直链过期重解析都靠它，
  // 不能只靠地址栏（最近播放直达时地址栏曾为空、重解析走不到）。
  String _currentSourceUrl = '';
  StreamChannel? _selected;
  StreamSegmentStats? _stats;
  String _status = '';
  final ParseDiagnostics _diag = ParseDiagnostics();
  int _parseGen = 0; // 解析代次：旧解析结果不覆盖新输入
  int _selectGen = 0; // 选频道代次：旧 open 流程不覆盖新频道
  Duration _watchdogPrevBuffered = Duration.zero;
  double _watchdogPrevPct = 0;
  Duration _bannerPrevPosition = Duration.zero;
  final Map<String, ChannelHealthStatus> _health = {};
  bool _healthChecking = false;

  Future<void> _checkChannelHealth() async {
    if (_healthChecking || _channels.isEmpty) return;
    setState(() { _healthChecking = true; _status = S.tr('正在检查频道健康…'); });
    try {
      final results = await ChannelHealthChecker()
          .checkAll(_channels.where((c) => !c.isPending).toList());
      if (!mounted) return;
      setState(() {
        for (final r in results) { _health[r.url] = r.status; }
        final dead = results.where((r) => r.status == ChannelHealthStatus.dead).length;
        final slow = results.where((r) => r.status == ChannelHealthStatus.slow).length;
        _status = S.tr('健康检查完成：{n} 个频道，失效 {d}，慢 {s}',
            {'n': '${results.length}', 'd': '$dead', 's': '$slow'});
      });
    } finally {
      if (mounted) setState(() => _healthChecking = false);
    }
  }
  bool _parsing = false;
  bool _playing = false; // 已打开频道、有画面可截图
  bool _isPlaying = false; // 播放器当前是否在播放（决定播放/暂停图标）
  bool _recording = false;
  bool _downloading = false;
  bool _dlCancelled = false;
  _MediaState _mediaState = _MediaState.player; // 单窗口当前显示态
  int _autoKind = 0; // 自动识别出的来源类型：0=M3U 1=流媒体平台 2=网盘
  int _page = 0; // 频道列表当前页（每页 20 条）
  static const int _pageSize = 20;
  // 左栏水平边距：输入区（状态/阶梯）与播放器卡片共用，
  // 保证阶梯行/进度条与播放器左右边缘严格对齐（单列/双栏一致）。
  static const double _hPad = 12;
  final TextEditingController _searchCtrl = TextEditingController();
  bool _showFavOnly = false; // 只看收藏
  bool _statusExpanded = false; // 状态文本默认 3 行，点一下展开看全诊断

  // 结果预览：截图字节（已打水印）或录像首帧
  Uint8List? _previewBytes;
  String? _resultPath;
  bool _previewIsVideo = false;

  // —— 播放器化（2026-12-11）：全屏 / 进度 / 倍速 / 频道切换 ——
  bool _fullscreen = false;
  int? _videoWidth;
  int? _videoHeight;
  bool _controlsVisible = true;
  Timer? _hideTimer; // 控制层自动隐藏
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  // 播放失败恢复：本次选频道是否已真正出画/出声、备选地址与
  // 重新解析各只自动试一次，防错误流反复触发死循环。
  bool _playbackStarted = false;
  bool _failureBannerShown = false; // 失败横幅待位置推进清除
  bool _fallbackTried = false;
  bool _previewChecked = false; // 本频道预览流判定只做一次
  bool _overrunNoted = false; // 进度超过总时长提示只报一次
  bool _reResolveTried = false;
  bool _liveReResolveTried = false; // 直播清单过期重解析只试一次
  int _liveMaxHeight = 480; // 直播快速起播档，清晰度菜单可切高
  bool _tlsRetryTried = false;
  bool _audioVariantTried = false;
  // 声音备选链各一级只试一次：备选地址（另一声音格式/合成流）
  // → 换 Innertube 客户端重解析 → 转交解析服务 → 如实报错。
  bool _audioAltClientTried = false;
  bool _audioBackendTried = false;
  bool _mergeTried = false;
  // 声音警告常驻状态区：位置推进改写「正在播放」时也要带上，
  // 不能警告一闪而过又变回静默无声。
  String _audioWarning = '';
  Duration? _audioWarningAt; // 瞬时解码警告的出错位置，推进越过后清除
  // 直播 stall 看门狗状态（重连中/已放弃/已恢复）：独立
  // 状态行常驻呈现，不被「正在播放」等文案覆盖，恢复后
  // 由播放器流清零（缺陷 1 的 UI 接线）。
  String _stallStatus = '';
  final Set<PlaybackVariant> _variantsTried = {};
  // 自动修复阶梯：失败分类 -> 修正选项重试，最多 3 次
  final Set<RepairAction> _repairTried = {};
  int _repairAttempts = 0;
  PlaybackOptionOverrides _repairOverrides = const PlaybackOptionOverrides();
  PlaybackProbeResult? _lastProbe; // 最近探针结论：中转兜底门控
  bool _recovering = false;
  bool _buffering = false;
  Duration _buffered = Duration.zero; // 已缓冲位置（缓冲进度条）
  double _bufferingPct = 0; // mpv 缓冲填充百分比 0–100
  // 状态区阶梯引导：解析 → 连接 → 缓冲 → 播放（失败如实终态）
  PlaybackStage _stage = PlaybackStage.idle;
  // 播放看门狗：open 后 10 秒位置没推进（黑屏一直缓冲）就
  // 自动降级回退（限高重解析 → 解析服务 → 如实报错），
  // 绝不无限转圈。状态栏在真正出画前只说「缓冲中」。
  Timer? _watchdogTimer;
  PlaybackFallbackStage _fallbackStage = PlaybackFallbackStage.primary;
  DateTime? _openStartedAt;
  // 正在进行的播放尝试代次（probe/open/音轨挂载未返回）：
  // 看门狗据此不抢先降级（见 watchdogNextStage 注释）。
  int? _attemptInFlightGen;
  String _lastSelectUrl = '';
  DateTime? _lastSelectAt;
  // 最近播放恢复代次：新点击作废旧恢复（旧重解析迟到
  // 不得抢播）；同条目 3 秒内连点去重。
  int _recentGen = 0;
  String _lastRecentKey = '';
  DateTime? _lastRecentAt;
  bool _positionAdvanced = false;
  bool _awaitingFirstFrame = false;
  double _rate = 1.0;
  bool _hwdecOffUser = false; // 用户手动软解（持久于本页）
  String _hwdecCurrent = ''; // mpv 回读的实际解码方式
  double? _dragValue; // 拖动进度条时的临时值（0~1）
  String _seekFlash = ''; // 双击快进/快退的瞬时提示
  Timer? _flashTimer;
  final List<StreamSubscription<dynamic>> _subs = [];

  // —— 熄屏/后台播放 + 睡眠定时（v0.17，Pro） ——
  Timer? _sleepTimer;
  int _sleepRemainSec = 0; // 睡眠定时剩余秒（0=未开启）
  bool _sleepAtEnd = false; // 播完本集自动停
  bool _pendingBgHint = false; // 免费版后台被暂停，回前台时引导一次
  bool _videoTrackOff = false; // 熄屏中已关视频轨

  // —— 播放器手势（v0.17 小件） ——
  double _volume = 100; // 0–100
  double? _brightness; // 0–1，首次手势时读系统值
  double _dragSeekDelta = 0; // 横滑累计秒数
  double _rateBeforeLongPress = 1.0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initPlayer();
    _registerBgHandler();
    _initSchedules();
    _showHelpIfFirstTime();
    final initial = widget.initialChannel;
    final entry = widget.initialEntry;
    if (entry != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _openRecentEntry(entry);
      });
    } else if (initial != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _selectChannel(initial);
      });
    }
  }

  /// 把通知栏/锁屏/耳机按键的指挥接到本页播放器。
  void _registerBgHandler() {
    final handler = bgAudioHandler;
    if (handler == null) return;
    handler.onPlay = () async => _player?.play();
    handler.onPause = () async => _player?.pause();
    handler.onSkipChannel = (delta) => _switchChannel(delta);
    handler.onSeek = (pos) async {
      await _player?.seek(pos);
      _pushBgState();
    };
    handler.onDuck = (duck) => _player?.setVolume(duck ? 25 : 100);
  }

  /// 把当前频道与播放状态推给系统媒体会话（通知栏显示）。
  void _pushBgState() {
    final handler = bgAudioHandler;
    final channel = _selected;
    if (handler == null || channel == null || !_playing) return;
    handler.updateItem(
      title: _recording ? '${channel.name} · ${S.tr('录制中')}' : channel.name,
      artUrl: channel.logo.isEmpty ? null : channel.logo,
      duration: isLiveDuration(_duration) ? null : _duration,
    );
    handler.updateState(
      playing: _isPlaying,
      position: _position,
      buffering: _buffering,
      speed: _rate,
    );
  }

  /// 熄屏/切后台：Pro 且开关开 → 关视频轨继续播（通知栏接管）；
  /// 否则暂停，免费版回前台时引导一次。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      if (!_playing || !_isPlaying) return;
      if (License.canBackgroundPlay && BgPlayPrefs.enabled) {
        _videoTrackOff = true;
        _player?.setVideoEnabled(false);
        _pushBgState();
      } else {
        _player?.pause();
        if (!License.canBackgroundPlay) _pendingBgHint = true;
      }
    } else if (state == AppLifecycleState.resumed) {
      if (_videoTrackOff) {
        _videoTrackOff = false;
        _player?.setVideoEnabled(true);
      }
      if (_pendingBgHint) {
        _pendingBgHint = false;
        _toast(S.tr('熄屏播放是解析会员（Pro）权益，解锁后切后台不断声'));
      }
    }
  }

  /// 核弹级串台修复（2026-12-19 真机：合并 231be73 后
  /// YouTube 声音仍盖在 B站画面上）：清轨/守卫都依赖 mpv
  /// 轨表如实报告，报告不全就清不掉。切台直接销毁整个
  /// mpv 句柄并新建播放器+VideoController——旧外挂音轨
  /// 随旧句柄物理消失，不存在迟到落地/残留选轨的可能。
  /// 代价：每次切台多一次播放器创建（毫秒级），可接受。
  void _recreatePlayer() {
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
    _player?.dispose();
    _playerSerial++;
    _videoWidth = null;
    _videoHeight = null;
    _isPlaying = false;
    _buffering = false;
    _initPlayer();
    _diag.log('player-recreated', 'serial=$_playerSerial');
  }

  void _initPlayer() {
    final p = StreamPlayer();
    _player = p;
    _controller = VideoController(p.player);
    // 播放状态以播放器流为准（手写状态会在卡顿/结束时脱节）；
    // 播放中保持屏幕常亮，暂停/离开页面即释放。
    _subs.add(p.playingStream.listen((playing) {
      if (!mounted || !identical(_player, p)) return;
      setState(() => _isPlaying = playing);
      _setWakelock(playing && _playing);
      if (playing) _armHideTimer();
      _pushBgState();
    }));
    _subs.add(p.positionStream.listen((pos) {
      if (!identical(_player, p)) return;
      if (pos > Duration.zero) _playbackStarted = true;
      // 瞬时解码警告：位置越过出错点 20 秒即清，不挂状态区
      // （抖音恢复后播 19 分钟仍挂「正在自动恢复」教训）。
      if (_audioWarning.isNotEmpty &&
          shouldClearTransientAudioWarning(
              errorPosition: _audioWarningAt, position: pos)) {
        _audioWarning = '';
        _audioWarningAt = null;
        if (mounted && _playing) {
          final name = _selected?.name ?? '';
          setState(() {
            _stage = PlaybackStage.playing;
            _status = S.tr(
                '正在播放「{name}」— 点画面出控制层，可全屏 / 截图 / 录像',
                {'name': name});
          });
        }
      }
      // 失败横幅清除：位置真实推进即清，不看其它标志
      // （真机 GB News 正常播、横幅却报 external file 失败）。
      final bannerPrev = _bannerPrevPosition;
      _bannerPrevPosition = pos;
      if (shouldClearFailureBanner(
          bannerShown: _failureBannerShown,
          prevPosition: bannerPrev,
          position: pos)) {
        _failureBannerShown = false;
        if (mounted) {
          final name = _selected?.name ?? '';
          setState(() {
            _stage = PlaybackStage.playing;
            _status =
                S.tr('正在播放「{name}」— 点画面出控制层，可全屏 / 截图 / 录像', {'name': name}) +
                    (_audioWarning.isEmpty ? '' : ' $_audioWarning');
          });
        }
      }
      // 真正出画的证据是位置推进：此前状态栏只说「缓冲中」，
      // 推进后才说「正在播放」，看门狗随之解除。
      if (pos > const Duration(milliseconds: 500) && !_positionAdvanced) {
        _positionAdvanced = true;
        // 真实出画推进 = 直链被证明可用，缓存条目受保护
        final provenSource = extractFirstUrl(_urlCtrl.text);
        if (provenSource.startsWith('http')) {
          unawaited(ResolvedStreamCache.instance.markProven(provenSource));
        }
        _watchdogTimer?.cancel();
        if (_awaitingFirstFrame && mounted) {
          _awaitingFirstFrame = false;
          final name = _selected?.name ?? '';
          setState(() {
            _stage = PlaybackStage.playing;
            _status =
                S.tr('正在播放「{name}」— 点画面出控制层，可全屏 / 截图 / 录像', {'name': name}) +
                    (_audioWarning.isEmpty ? '' : ' $_audioWarning');
          });
        } else {
          _awaitingFirstFrame = false;
        }
      }
      // 进度超过总时长：容器时长与实际可播不一致，如实
      // 提示一次，时间显示钳制（见控制层），不假装在播。
      if (!_overrunNoted &&
          _duration > Duration.zero &&
          pos > _duration + const Duration(seconds: 3)) {
        _overrunNoted = true;
        _diag.log('position-overrun', 'pos=$pos dur=$_duration');
        if (mounted) {
          setState(() => _status =
              '$_status ${S.tr('播放进度已超过标注时长，流可能不完整。')}');
        }
      }
      if (!mounted) return;
      // 睡眠定时「播完本集」：接近结尾自动暂停
      if (_sleepAtEnd &&
          !isLiveDuration(_duration) &&
          pos >= _duration - const Duration(seconds: 1)) {
        _sleepAtEnd = false;
        p.pause();
        _toast(S.tr('本集播完，已暂停播放'));
      }
      // 常驻进度条按秒刷新（控制层隐藏时也要走字）。
      if (pos.inSeconds != _position.inSeconds) {
        setState(() => _position = pos);
      } else {
        _position = pos;
      }
    }));
    _subs.add(p.widthStream.listen((w) { if (mounted && identical(_player, p) && w != _videoWidth) setState(() => _videoWidth = w); }));
    _subs.add(p.heightStream.listen((h) { if (mounted && identical(_player, p) && h != _videoHeight) setState(() => _videoHeight = h); }));
    _subs.add(p.durationStream.listen((dur) {
      if (!identical(_player, p)) return;
      if (dur > Duration.zero) _playbackStarted = true;
      if (!mounted) return;
      setState(() => _duration = dur);
      // 预览流识别：目标时长已知、实际可播远短于目标，
      // 有备选候选就自动换备选，没有就如实提示疑似预览
      // （Facebook 只抓到 10 秒预览、进度跑过时长教训）。
      final channel = _selected;
      if (!_previewChecked &&
          channel != null &&
          _playing &&
          isPreviewSuspect(expectedSec: channel.durationSec, actual: dur)) {
        _previewChecked = true;
        _diag.log('preview-suspect',
            'expected=${channel.durationSec}s actual=$dur fallback=${channel.fallbackUrl.isNotEmpty}');
        if (!_fallbackTried && channel.fallbackUrl.isNotEmpty) {
          unawaited(_tryFallbackChannel(channel,
              status: S.tr('当前流疑似只有预览片段（{a}，目标约 {e}），正在改播备选地址…', {
                'a': formatPlaybackTime(dur),
                'e': formatPlaybackTime(
                    Duration(seconds: channel.durationSec)),
              })));
        } else {
          _audioWarning = S.tr(
              '当前流可能只是预览片段（可播 {a}，目标约 {e}），完整内容可能需要登录或换一条链接。',
              {
                'a': formatPlaybackTime(dur),
                'e': formatPlaybackTime(
                    Duration(seconds: channel.durationSec)),
              });
          setState(() => _status = '$_status $_audioWarning');
        }
      }
    }));
    // 播放器错误：不再黑屏沉默。未开始播放时先自动回退备选地址，
    // 再不行重新解析一次拿新地址；都失败把诊断写进状态栏。
    _subs.add(p.errorStream.listen((e) {
      if (identical(_player, p)) _onPlayerError(e);
    }));
    // 直播卡顿看门狗：重连/放弃/恢复如实进状态区，
    // 不能让用户对着冻结画面猜（缺陷 1）。
    _subs.add(p.stallStatusStream.listen((s) {
      if (!identical(_player, p)) return;
      if (s.isNotEmpty) _diag.log('stall-status', s);
      if (!mounted) return;
      // 看门狗同清单重连试满：清单多半已过期，重解析拿
      // 新清单播直播边缘（只试一次，防死循环）。
      if (p.stallGaveUp) unawaited(_reResolveLiveOnce());
      if (s == _stallStatus) return;
      setState(() => _stallStatus = s);
    }));
    _subs.add(p.bufferingStream.listen((b) {
      if (!mounted || !identical(_player, p)) return;
      setState(() => _buffering = b);
    }));
    // 缓冲进度（状态区进度条 + 播放器内缓冲条/进度条缓冲段）：
    // 只在变化够明显时重建，避免高频流拖慢整页。
    _subs.add(p.bufferStream.listen((buf) {
      if (!mounted || !identical(_player, p)) return;
      if ((buf.inSeconds - _buffered.inSeconds).abs() >= 1 ||
          (buf == Duration.zero && _buffered != Duration.zero)) {
        setState(() => _buffered = buf);
      } else {
        _buffered = buf;
      }
    }));
    _subs.add(p.bufferingPercentageStream.listen((pct) {
      if (!mounted || !identical(_player, p)) return;
      if ((pct - _bufferingPct).abs() >= 1 || pct == 0 || pct >= 100) {
        setState(() => _bufferingPct = pct);
      } else {
        _bufferingPct = pct;
      }
    }));
    // 点播连播：真播完（位置接近总时长）才下一频道；
    // 流提前 EOF（位置远未到结尾）是断流，同集重开续播，
    // 不能误判播完跳集（B站第一集播 8 分钟跳第二集教训）。
    _subs.add(p.completedStream.listen((done) {
      if (!done || !mounted || !_playing || !identical(_player, p)) return;
      final pos = p.position;
      final dur = p.duration;
      final decision = completedDecision(position: pos, duration: dur);
      _diag.log('completed',
          'pos=$pos dur=$dur decision=$decision channels=${_channels.length}');
      switch (decision) {
        case CompletedDecision.ignore:
          return;
        case CompletedDecision.recoverPrematureEnd:
          if (_recording) return;
          if (p.recoverPrematureEnd()) {
            _toast(S.tr('播放中断，正在从原位置自动恢复'));
          }
          return;
        case CompletedDecision.advance:
          if (_sleepAtEnd || _recording || _channels.length <= 1) return;
          _toast(S.tr('自动播放下一频道'));
          _switchChannel(1);
      }
    }));
  }

  Future<void> _setWakelock(bool on) async {
    try {
      if (on) {
        await WakelockPlus.enable();
      } else {
        await WakelockPlus.disable();
      }
    } catch (_) {
      // 个别平台不支持时静默：常亮是体验优化，不能拖垮播放
    }
  }

  @override
  void dispose() {
    _recordHistory(); // 离开页面存断点
    WidgetsBinding.instance.removeObserver(this);
    _recordLimitTimer?.cancel();
    _scheduleTimer?.cancel();
    _hideTimer?.cancel();
    _flashTimer?.cancel();
    _sleepTimer?.cancel();
    _watchdogTimer?.cancel();
    unawaited(_clipBuffer.stop());
    // 注销媒体会话指挥并撤下通知（页面没了，通知不能留着指挥空气）
    final handler = bgAudioHandler;
    if (handler != null) {
      handler.onPlay = null;
      handler.onPause = null;
      handler.onSkipChannel = null;
      handler.onSeek = null;
      handler.onDuck = null;
      handler.shutdown();
    }
    for (final s in _subs) {
      s.cancel();
    }
    _setWakelock(false);
    if (_fullscreen) {
      setDesktopFullScreen(false);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    }
    _recorder?.stop();
    unawaited(_obsRelay?.stop() ?? Future<void>.value());
    _player?.dispose();
    _urlCtrl.dispose();
    _urlFocus.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _showHelpIfFirstTime() async {
    await Future<void>.delayed(const Duration(milliseconds: 300));
    if (!mounted) return;
    _showHelp();
  }

  void _showHelp() {
    // 按当前地址栏里的内容自动判断该显示哪份引导，而不是让用户先选来源
    // （粘贴整段分享文案时先截出网址再判断）
    final typed = extractFirstUrl(_urlCtrl.text);
    final detected = typed.isEmpty ? null : StreamResolvers.detect(typed);
    if (detected is YoutubeResolver) {
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(S.tr('怎么拿到直链')),
          content: SingleChildScrollView(
              child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: _guideYouTube(),
          )),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx), child: Text(S.tr('明白了'))),
          ],
        ),
      );
      return;
    }
    final kind = detected == null
        ? _autoKind
        : (detected is M3uStreamResolver
            ? 0
            : (detected is CloudDiskStreamResolver ? 2 : 1));
    final guide = kind == 0
        ? _guideM3u()
        : kind == 1
            ? _guidePlatform()
            : _guideCloud();
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('怎么拿到直链')),
        content: SingleChildScrollView(
            child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: guide,
        )),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: Text(S.tr('明白了'))),
        ],
      ),
    );
  }

  List<Widget> _guideM3u() => [
        Text(S.tr('1. 如果你用 TiviMate / Televizo'),
            style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text(S.tr('电视上：设置 → 播放列表 → 你的播放列表，里面那个 http:// 开头的链接就是。\n')),
        Text(S.tr('2. 如果是自己推的流'),
            style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text(S.tr('OBS / 推流软件里配置的 rtmp 或 hls 地址。\n')),
        Text(S.tr('只播你自己的流。已加密（AES-128）的流不支持。截图、录像仅用于你有权保存的内容。'),
            style: const TextStyle(fontSize: 12)),
      ];

  List<Widget> _guidePlatform() => [
        Text(S.tr('自建后端（一劳永逸，推荐）'),
            style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text(S.tr(
            '在自己的电脑/NAS 上跑项目自带的解析后端（设置 → 解析服务 →「如何自建解析后端？」有最短步骤），抖音、快手、小红书、微博、X、Instagram、Facebook、Reddit 等平台的分享链接贴进来就能直接播。')),
        const SizedBox(height: 10),
        Text(S.tr('Vimeo（付费账号）'),
            style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text(S.tr(
            '视频库 → 三点菜单 → Video file links → Play the video → Copy Link，复制官方 m3u8/MP4 直链。')),
        const SizedBox(height: 10),
        Text(S.tr('Netflix / Disney+ 等'),
            style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text(S.tr('官方不提供直链且条款禁止下载，本工具不支持。')),
        const SizedBox(height: 10),
        Text(S.tr('只播你有权保存的内容。'), style: const TextStyle(fontSize: 12)),
      ];

  List<Widget> _guideYouTube() => [
        Text(S.tr('YouTube（App 内直解）'),
            style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text(S.tr('贴视频链接（watch / youtu.be / Shorts 都行），App 直接解析出可播放的画面。')),
        const SizedBox(height: 10),
        Text(S.tr('只支持公开视频；需要登录、会员或年龄验证的内容会如实提示，本工具不绕过。')),
        const SizedBox(height: 10),
        Text(S.tr(
            '优先取带声音的合成流；只有分离音视频流时自动合流播放（画面+声音两条流同播）；仍不行且配置了自建解析服务时自动转交处理。')),
        const SizedBox(height: 10),
        Text(S.tr('只播你有权保存的内容。'), style: const TextStyle(fontSize: 12)),
      ];

  List<Widget> _guideCloud() => [
        Text(S.tr('Google Drive'),
            style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text(S.tr(
            '公开分享文件 → 取文件 ID → 拼成 drive.google.com/uc?export=download&id=ID。非官方规则，可能失效。')),
        const SizedBox(height: 10),
        Text(S.tr('Dropbox'),
            style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text(S.tr('分享链接末尾 dl=0 改成 dl=1，保留 rlkey。')),
        const SizedBox(height: 10),
        Text(S.tr('OneDrive'),
            style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text(S.tr('公开分享后取直链；改写规则未文档化、可能失效。')),
        const SizedBox(height: 10),
        Text(S.tr('只取你有权保存的文件；分享页需先转成直链。'),
            style: const TextStyle(fontSize: 12)),
      ];

  Future<void> _parse({bool afterYuanbaoLogin = false}) async {
    final gen = ++_parseGen;
    _selectGen++; // 新解析作废在途选台，旧 open 不得迟到上屏
    unawaited(_player?.stop() ?? Future<void>.value());
    bool stale() => gen != _parseGen || !mounted;
    // 诊断在入口就清：早期返回（非法地址/DRM 引导/免费
    // 门控）也不能带着上一轮日志误导复制诊断（P1）。
    _diag.clear();
    // 磁力链接自动识别：转到磁力任务中心走添加流程
    // （合规确认与注册版门控在任务中心内，不在此绕过）。
    final magnet = extractMagnetLink(_urlCtrl.text);
    if (magnet != null) {
      await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => MagnetPage(initialMagnet: magnet),
      ));
      return;
    }
    // 粘贴的是整段分享文案（带标题汉字）时，先自动截出网址本体并回填，
    // 不再让用户自己从文案里抠链接
    final url = extractFirstUrl(_urlCtrl.text);
    if (url != _urlCtrl.text.trim()) _urlCtrl.text = url;
    if (!url.startsWith('http')) {
      _diag.log('parse-rejected', 'not http url');
      _toast(S.tr('请输入 http:// 或 https:// 开头的地址'));
      return;
    }
    // DRM/付费墙平台（Coupang Play/TVING/Wavve/CatchPlay/
    // Netflix）：不认领解析、不绕 DRM 与地区限制，如实引导。
    final guideOnly = guideOnlyPlatformFor(url);
    if (guideOnly != null) {
      _diag.logUrl('parse-guide-only', url, guideOnly);
      setState(() {
        _stage = PlaybackStage.failed;
        _status = S.tr(
            '{p} 是 DRM/付费墙平台，本工具无法提取播放地址（不绕 DRM、不绕地区限制）。请在 {p} 官方 App 观看；自有文件可贴直链播放。',
            {'p': guideOnly});
      });
      return;
    }
    // 自动识别：一个地址栏，按链接内容选解析器（不再让用户手动选来源）
    final resolver = StreamResolvers.detect(url) ?? StreamResolvers.m3u;
    _autoKind = resolver is M3uStreamResolver
        ? 0
        : (resolver is CloudDiskStreamResolver ? 2 : 1);
    // 平台/网盘直链属注册版来源（免费版弹升级引导）
    if (License.sourceNeedsPro(_autoKind) && !License.isPro) {
      _diag.log('parse-pro-gate', 'kind=$_autoKind');
      _showUpgradeDialog();
      return;
    }
    setState(() {
      _parsing = true;
      _stage = PlaybackStage.parsing;
      _buffered = Duration.zero;
      _bufferingPct = 0;
      _status = S.tr('正在解析链接…');
      _channels = const [];
      _selected = null;
      _playing = false;
      _isPlaying = false;
      _mediaState = _MediaState.player;
      _previewBytes = null;
      _resultPath = null;
      _previewIsVideo = false;
      _stats = null;
      _playbackStarted = false;
      _fallbackTried = false;
      _reResolveTried = false;
      _liveReResolveTried = false;
      _tlsRetryTried = false;
      _audioVariantTried = false;
      _variantsTried.clear();
    });
    try {
      _diag.logUrl('parse', url, 'resolver=${resolver.runtimeType}');
      // 解析缓存：新鲜条目直接用；临近到期/stale 先重解析、
      // 失败回退缓存（解析有波动，不让一次失败毁掉上次成功）。
      final lookup = await ResolvedStreamCache.instance.lookup(url);
      if (stale()) return;
      final ResolvedStream resolved;
      if (lookup != null &&
          lookup.freshness == CacheFreshness.fresh &&
          lookup.result.channels.isNotEmpty) {
        _diag.log('parse-cache',
            'hit channels=${lookup.result.channels.length} proven=${lookup.proven}');
        resolved = ResolvedStream(
            channels: lookup.result.channels,
            sourceUrl: lookup.result.sourceUrl,
            diagnostics: lookup.result.diagnostics);
      } else {
        ResolvedStream? fresh;
        try {
          fresh = await ResolvedStreamCache.instance
              .dedupe(url, () => resolver.resolve(url));
        } catch (_) {
          if (lookup == null) rethrow;
          _diag.log('parse-cache',
              'revalidate failed, fallback ${lookup.freshness.name}');
        }
        if (stale()) return;
        if (fresh != null && fresh.channels.isNotEmpty) {
          resolved = fresh;
          await ResolvedStreamCache.instance.put(
              url,
              CachedResolvedStream(
                  channels: resolved.channels,
                  sourceUrl: resolved.sourceUrl,
                  diagnostics: resolved.diagnostics));
        } else if (lookup != null && lookup.result.channels.isNotEmpty) {
          _diag.log('parse-cache',
              'fallback ${lookup.freshness.name} channels=${lookup.result.channels.length}');
          resolved = ResolvedStream(
              channels: lookup.result.channels,
              sourceUrl: lookup.result.sourceUrl,
              diagnostics: lookup.result.diagnostics);
        } else {
          resolved = fresh ?? const ResolvedStream(channels: []);
        }
      }
      _diag.log('parse', 'channels=${resolved.channels.length} '
          'groups=${resolved.channels.map((c) => c.group).toSet().join(",")}');
      if (resolved.diagnostics.isNotEmpty) {
        _diag.log('parse-diagnostics', resolved.diagnostics);
      }
      if (stale()) return;
      // 解析成功，地址存入历史（免费+注册都有）
      if (stale()) return;
      setState(() {
        _channels = resolved.channels;
        _currentSourceUrl =
            resolved.sourceUrl.isNotEmpty ? resolved.sourceUrl : url;
        _parsing = false;
        _page = 0;
        _stage = resolved.channels.isEmpty
            ? PlaybackStage.failed
            : PlaybackStage.parsed;
        _status = resolved.channels.isEmpty
            ? S.tr('解析完成，但没解析出频道，检查地址是否正确')
            : S.tr(
                '解析成功，共 {n} 个频道，点一个开始播放', {'n': '${resolved.channels.length}'});
      });
    } on YuanbaoLoginRequiredException catch (e) {
      _diag.log('parse-failed', 'yuanbao-login-required ${e.message}');
      if (stale()) return;
      setState(() {
        _parsing = false;
        _stage = PlaybackStage.failed;
        _status = S.tr('解析失败：{m}', {'m': e.message});
      });
      if (!afterYuanbaoLogin && mounted) {
        final ok = await YuanbaoLoginPage.show(context);
        if (ok && mounted) await _parse(afterYuanbaoLogin: true);
      }
    } on StreamSourceException catch (e) {
      _diag.log('parse-failed', e.message);
      if (stale()) return;
      setState(() {
        _parsing = false;
        _stage = PlaybackStage.failed;
        _status = S.tr('解析失败：{m}', {'m': e.message});
      });
    } catch (e) {
      _diag.log('parse-failed', '$e');
      if (stale()) return;
      setState(() {
        _parsing = false;
        _stage = PlaybackStage.failed;
        _status = S.tr('解析失败：{e}', {'e': '$e'});
      });
    }
  }

  /// 记录当前频道断点（切频道/离开页面时）。
  void _recordHistory() {
    final channel = _selected;
    if (channel == null || !_playing) return;
    // 视频号本机解密代理是临时地址，重启即失效，不记最近播放；
    // 重新贴分享链接即可再解析。
    if (WxDecryptProxy.isProxyUrl(channel.url)) return;
    PlayHistory.record(
      url: channel.url.isEmpty ? _urlCtrl.text.trim() : channel.url,
      name: channel.name,
      logo: channel.logo,
      headers: channel.headers,
      audioUrl: channel.audioUrl,
      audioHeaders: channel.audioHeaders,
      fallbackUrl: channel.fallbackUrl,
      positionSec: _position.inSeconds,
      durationSec: _duration.inSeconds,
      sourceUrl: _currentSourceUrl.isNotEmpty
          ? _currentSourceUrl
          : extractFirstUrl(_urlCtrl.text),
      channels: _channels,
    );
  }

  /// 点最近播放：恢复频道列表（集数/档位）+ 原始链接回填
  /// 地址栏，再播当时那一集并带断点。旧记录无快照/原始
  /// 链接时退回单条播放（直链过期则无从重解析，如实失败）。
  Future<void> _openRecentEntry(PlayHistoryEntry e) async {
    // 同条目 3 秒内连点去重；点不同条目不被在途恢复
    // 挡住——新点击作废旧恢复，旧重解析迟到不抢播。
    final key = '${e.sourceUrl}|${e.url}|${e.name}';
    final now = DateTime.now();
    if (key == _lastRecentKey &&
        _lastRecentAt != null &&
        now.difference(_lastRecentAt!) < const Duration(seconds: 3)) {
      _diag.log('recent-restore-ignored', 'name=${e.name}');
      return;
    }
    _lastRecentKey = key;
    _lastRecentAt = now;
    final gen = ++_recentGen;
    _parseGen++; // 作废在途解析，旧结果不覆盖本次恢复
    _selectGen++; // 作废在途选台
    // 立即停旧画面并明示状态：重解析慢时旧内容继续播
    // 会让用户以为点了 A 却在播 B（串台观感）。
    _recordHistory();
    unawaited(_player?.stop() ?? Future<void>.value());
    setState(() {
      _playing = false;
      _isPlaying = false;
      _selected = null;
      _stage = PlaybackStage.parsing;
      _status = S.tr('正在恢复「{name}」…', {'name': e.name});
      if (e.sourceUrl.isNotEmpty) _urlCtrl.text = e.sourceUrl;
    });
    await _openRecentEntryOnce(e, gen);
  }

  Future<void> _openRecentEntryOnce(PlayHistoryEntry e, int gen) async {
    bool stale() => gen != _recentGen || !mounted;
    // 已缓存离线文件优先：断网也能播，不走重解析。
    final cachedPath = await MediaCache.localPathFor(cacheKeyFor(
        sourceUrl: e.sourceUrl, name: e.name, url: e.url));
    if (stale()) return;
    if (cachedPath != null) {
      _diag.log('recent-restore', 'offline-cache name=${e.name}');
      await _selectChannel(
        StreamChannel(name: e.name, url: cachedPath, group: S.tr('离线缓存')),
        startPosition:
            e.positionSec > 0 ? Duration(seconds: e.positionSec) : null,
      );
      return;
    }
    // 签名直链过期：先按原始链接重解析拿新直链，按快照
    // 下标定位原集；重解析失败/定位不到退回快照如实尝试，
    // 绝不播重解析列表的第一条冒充（点 A 出 B）。
    if (shouldReResolveRecent(e, DateTime.now().millisecondsSinceEpoch)) {
      try {
        final resolver = StreamResolvers.detect(e.sourceUrl);
        if (resolver != null) {
          final resolved = await ResolvedStreamCache.instance
              .dedupe(e.sourceUrl, () => resolver.resolve(e.sourceUrl));
          if (stale()) return;
          final fresh = resolved.channels;
          final target = matchReResolvedChannel(fresh, e);
          if (target != null) {
            setState(() {
              _channels = fresh;
              _currentSourceUrl = e.sourceUrl;
              _urlCtrl.text = e.sourceUrl;
              final idx = fresh.indexOf(target);
              _page = idx < 0 ? 0 : idx ~/ _pageSize;
            });
            _diag.log('recent-restore',
                'channels=${fresh.length} source=true reResolved=true '
                'resume=${e.positionSec}s name=${e.name}');
            await _selectChannel(target,
                startPosition:
                    e.positionSec > 0 ? Duration(seconds: e.positionSec) : null);
            return;
          }
          _diag.log('recent-re-resolve-unmatched', 'name=${e.name}');
        }
      } catch (err) {
        if (stale()) return;
        _diag.log('recent-re-resolve-failed', '$err');
      }
    }
    if (stale()) return;
    final restored = e.channels.isNotEmpty
        ? e.channels
        : [
            StreamChannel(
              name: e.name,
              url: e.url,
              logo: e.logo,
              headers: e.headers,
              audioUrl: e.audioUrl,
              audioHeaders: e.audioHeaders,
              fallbackUrl: e.fallbackUrl,
              durationSec: e.durationSec,
            )
          ];
    final matched = matchRestoredChannel(restored, e.url, e.name);
    // 快照里找不到原集（url+name 都对不上）就播条目本身，
    // 不播快照第一条冒充。
    final target = (matched != null &&
            (matched.url == e.url || matched.name == e.name))
        ? matched
        : StreamChannel(
            name: e.name,
            url: e.url,
            logo: e.logo,
            headers: e.headers,
            audioUrl: e.audioUrl,
            audioHeaders: e.audioHeaders,
            fallbackUrl: e.fallbackUrl,
            durationSec: e.durationSec,
          );
    setState(() {
      _channels = restored;
      _currentSourceUrl = e.sourceUrl;
      if (e.sourceUrl.isNotEmpty) _urlCtrl.text = e.sourceUrl;
      final idx = restored.indexOf(target);
      _page = idx < 0 ? 0 : idx ~/ _pageSize;
    });
    _diag.log('recent-restore',
        'channels=${restored.length} source=${e.sourceUrl.isNotEmpty} '
        'resume=${e.positionSec}s name=${e.name}');
    await _selectChannel(target,
        startPosition:
            e.positionSec > 0 ? Duration(seconds: e.positionSec) : null);
  }

  /// 点频道：让播放器真正播放这个流，画面显示在播放区。
  /// 占位频道（B站长合集）点选按需解析：解析该集后原地
  /// 替换占位（保持列表位置），再播放；失败保留占位可重试。
  Future<void> _resolvePendingChannel(StreamChannel c) async {
    if (_parsing) return;
    final selectGenAtStart = _selectGen;
    final parseGenAtStart = _parseGen;
    setState(() {
      _parsing = true;
      _stage = PlaybackStage.parsing;
      _status = S.tr('正在解析「{name}」…', {'name': c.name});
    });
    try {
      final resolver = StreamResolvers.detect(c.pendingSourceUrl);
      if (resolver == null) throw StateError('no resolver');
      final resolved = await ResolvedStreamCache.instance
          .dedupe(c.pendingSourceUrl, () => resolver.resolve(c.pendingSourceUrl));
      if (!mounted) return;
      if (resolved.channels.isEmpty) {
        setState(() => _status = S.tr('这一集没有解析到可播放地址，可稍后重试'));
        return;
      }
      unawaited(ResolvedStreamCache.instance.put(
          c.pendingSourceUrl,
          CachedResolvedStream(
              channels: resolved.channels,
              sourceUrl: resolved.sourceUrl,
              diagnostics: resolved.diagnostics)));
      final idx = _channels.indexOf(c);
      setState(() {
        if (idx >= 0) {
          _channels = [
            ..._channels.sublist(0, idx),
            ...resolved.channels,
            ..._channels.sublist(idx + 1),
          ];
        }
      });
      // 解析期间用户已切台/新解析：只更新列表，不抢播。
      if (_selectGen != selectGenAtStart || _parseGen != parseGenAtStart) {
        _diag.log('pending-resolve-stale', 'name=${c.name}');
        return;
      }
      await _selectChannel(resolved.channels.first);
    } catch (e) {
      if (mounted) {
        setState(() {
          _stage = PlaybackStage.failed;
          _status = S.tr('这一集解析失败：{e}。占位保留，可重试或换一集。', {'e': '$e'});
        });
      }
    } finally {
      if (mounted) setState(() => _parsing = false);
    }
  }

  Future<void> _selectChannel(StreamChannel c,
      {bool keepRecovery = false,
      bool tlsVerify = true,
      PlaybackVariant variant = PlaybackVariant.normal,
      PlaybackFallbackStage? stage,
      Duration? startPosition}) async {
    if (c.isPending) {
      await _resolvePendingChannel(c);
      return;
    }
    if (_recording) {
      _toast(S.tr('录制中请先停止'));
      return;
    }
    // 双击/误触去重：同一地址 3 秒内重复点选会打断正在
    // 加载的 open（直播清单加载要数秒），直接忽略并留诊断。
    final selectUrl = c.url.isEmpty ? _urlCtrl.text.trim() : c.url;
    final lastAt = _lastSelectAt;
    if (lastAt != null &&
        shouldIgnoreDuplicateSelect(
            url: selectUrl,
            lastUrl: _lastSelectUrl,
            sinceLastSelect: DateTime.now().difference(lastAt),
            keepRecovery: keepRecovery)) {
      _diag.log('duplicate-select-ignored', 'name=${c.name}');
      return;
    }
    _lastSelectUrl = selectUrl;
    _lastSelectAt = DateTime.now();
    _recordHistory(); // 先存旧频道断点
    final gen = ++_selectGen;
    bool stale() => gen != _selectGen || !mounted;
    // 切台（非同频道恢复阶梯）销毁旧 mpv 句柄重建：
    // 旧声音物理上不可能串到新画面。恢复阶梯
    // （keepRecovery）同频道重试，复用句柄保进度/缓冲。
    if (shouldRecreatePlayerOnSelect(keepRecovery: keepRecovery)) {
      _recreatePlayer();
    }
    final player = _player;
    if (player == null) return;
    _watchdogPrevBuffered = Duration.zero;
    _watchdogPrevPct = 0;
    _bannerPrevPosition = Duration.zero;
    final url = c.url.isEmpty ? _urlCtrl.text.trim() : c.url;
    // OBS 交付中切台：上游原地跟随新频道，OBS 地址不变；
    // 状态条随下面的 setState 刷新频道名，不弹 toast 打扰。
    final obs = _obsRelay;
    if (obs != null && url.isNotEmpty && url != obs.sourceUrl) {
      obs.swapSource(
          sourceUrl: url, headers: c.headers, sourceName: c.name);
    }
    setState(() {
      _selected = c;
      _mediaState = _MediaState.player;
      _previewBytes = null;
      _resultPath = null;
      _previewIsVideo = false;
      _stats = null;
      _position = Duration.zero;
      _duration = Duration.zero;
      _rate = 1.0;
      _stage = PlaybackStage.connecting;
      _buffered = Duration.zero;
      _bufferingPct = 0;
      _status = S.tr('解析成功，正在连接播放服务器「{name}」…', {'name': c.name});
      _playbackStarted = false;
      _failureBannerShown = false;
      _positionAdvanced = false;
      _awaitingFirstFrame = true;
      _openStartedAt = DateTime.now();
      if (stage != null) {
        _fallbackStage = stage;
      } else if (!keepRecovery) {
        _fallbackStage = PlaybackFallbackStage.primary;
      }
      _audioWarning = '';
      _audioWarningAt = null;
      _stallStatus = ''; // 换频道/重试：旧频道的重连状态不带过来
      if (!keepRecovery) {
        _fallbackTried = false;
        _previewChecked = false;
        _overrunNoted = false;
        _reResolveTried = false;
        _liveReResolveTried = false;
        _liveMaxHeight = 480;
        _tlsRetryTried = false;
        _audioVariantTried = false;
        _audioAltClientTried = false;
        _audioBackendTried = false;
        _mergeTried = false;
        _variantsTried.clear();
        _repairTried.clear();
        _repairAttempts = 0;
        _repairOverrides = const PlaybackOptionOverrides();
        _lastProbe = null;
      }
    });
    _armWatchdog();
    final attemptWatch = Stopwatch()..start();
    _attemptInFlightGen = gen;
    _diag.log('play-attempt',
        'gen=$gen name=${c.name} form=${c.audioUrl.isEmpty ? 'single' : 'pair'} '
        'stage=${stage ?? _fallbackStage} variant=$variant tlsVerify=$tlsVerify '
        'fallback=${c.fallbackUrl.isEmpty ? 'none' : (c.fallbackAudioUrl.isEmpty ? 'single' : 'pair')}');
    try {
      // HLS 独立音轨（X/YouTube 清单声音不在视频变体里）：
      // 显式选画面变体 + 把声音播单作外挂音轨同播，不靠 mpv
      // 自选 rendition（真机出现过只播无声画面）。探测带
      // 分类诊断：探测失败照原地址播不拖垮播放，但必须如实
      // 警告可能无声；清单声明独立音轨却无可用声音地址时
      // 直接改播备选，不播注定无声的画面。合流频道已有
      // audioUrl 不重复探测。
      var playUrl = url;
      var playAudioUrl = c.audioUrl;
      var alternateAudioUrl = '';
      var audioDiagnostic = '';
      if (playAudioUrl.isEmpty && !c.effectiveIsLive && isHlsPlaylistUrl(url)) {
        final probe =
            await probeSeparateAudioSelection(url, headers: c.headers);
        if (stale()) return;
        _diag.log('separate-audio-probe',
            'stage=${probe.stage} ${probe.diagnostic}');
        final selection = probe.selection;
        if (probe.stage == SeparateAudioProbeStage.separateAudio &&
            selection != null) {
          playUrl = selection.videoUrl;
          playAudioUrl = selection.audioUrl;
          alternateAudioUrl = selection.alternateAudioUrl;
        } else if (probe.probeFailed) {
          audioDiagnostic = probe.diagnostic;
          if (probe.stage == SeparateAudioProbeStage.missingRendition &&
              !_fallbackTried &&
              c.fallbackUrl.isNotEmpty) {
            await _tryFallbackChannel(c,
                status: S.tr('{d}，正在改播备选地址…', {'d': audioDiagnostic}));
            return;
          }
          _audioWarning = S.tr('{d}。若现在没有声音，请重新解析这条链接，或配置自建解析服务后自动转交处理。',
              {'d': audioDiagnostic});
        }
      }
      // 备选声音格式（同画面另一声音地址）供合并层换格式重试。
      if (alternateAudioUrl.isEmpty &&
          c.fallbackUrl.isNotEmpty &&
          c.fallbackUrl == playUrl &&
          c.fallbackAudioUrl.isNotEmpty &&
          c.fallbackAudioUrl != playAudioUrl) {
        alternateAudioUrl = c.fallbackAudioUrl;
      }
      // 双轨流式播放（2026-12-15）：分离音视频直接双轨
      // 同播（mpv audio-files 预置），不再先整文件下载
      // 合并——下载 403 曾让合流根本执行不了、黑屏等待。
      // 下载合并降为双轨挂载失败后的兜底一级（见下方
      // 备选链），下载/录像功能仍走合并。
      var mergeDiagnostic = '';
      // 播放探针：首字节分类喂选项（清单强制 demuxer、
      // MP4 明确不强制、HTML 错误页如实警告），探针失败
      // 不拖垮播放。本地合并产物/本机代理不探。
      var overrides = _repairOverrides.merge(PlaybackOptionOverrides(
          hwdecOff: _hwdecOffUser ? true : null));
      if (shouldProbePlaybackUrl(playUrl)) {
        // 直播选档与播放探针并行（两者都拉 master，串行
        // 白等一轮往返，真机起播 6.6s 偏慢 2026-12-16）。
        // 直播选档：master 交 mpv 自选最高档在真机分段
        // EOF 不出画（分段探针却 200），改 App 选变体清单
        // 直给 mpv（默认 ≤480p 快速起播，清晰度菜单切高），
        // EXT-X-MEDIA 独立音频 rendition 外挂同播；
        // 选不出回退 master。resolveLiveHlsVariant 不抛错。
        final liveFuture = (c.effectiveIsLive &&
                playAudioUrl.isEmpty &&
                isHlsPlaylistUrl(playUrl))
            ? resolveLiveHlsVariant(playUrl,
                headers: c.headers.isEmpty ? null : c.headers,
                maxHeight: _liveMaxHeight,
                variant: variant)
            : null;
        // variant 必须与随后 open 的形态一致（缺陷 8）：
        // 403 换形态重试时探针也换出口，结论才对得上 mpv。
        final probe = await probePlaybackUrl(playUrl,
            headers: c.headers.isEmpty ? null : c.headers, variant: variant);
        if (stale()) return;
        _lastProbe = probe;
        _diag.log('playback-probe',
            'gen=$gen elapsedMs=${attemptWatch.elapsedMilliseconds} ${probe.summary}');
        if (probe.kind == ProbeContentKind.hlsPlaylist) {
          overrides = overrides
              .merge(const PlaybackOptionOverrides(forceHlsDemuxer: true));
          if (liveFuture != null) {
            final live = await liveFuture;
            if (stale()) return;
            _diag.log('live-variant',
                'gen=$gen elapsedMs=${attemptWatch.elapsedMilliseconds} ${live.diagnostic} '
                'buffer=${liveBufferTargetSecs}s fill=${liveBufferFillSecs}s');
            final sel = live.selection;
            if (sel != null) {
              playUrl = sel.videoUrl;
              playAudioUrl = sel.audioUrl;
              if (alternateAudioUrl.isEmpty) {
                alternateAudioUrl = sel.alternateAudioUrl;
              }
            }
          }
        } else if (probe.kind == ProbeContentKind.mp4 ||
            probe.kind == ProbeContentKind.ts) {
          overrides = overrides
              .merge(const PlaybackOptionOverrides(forceHlsDemuxer: false));
        } else if (probe.kind == ProbeContentKind.htmlError) {
          _audioWarning = S.tr(
              '探针发现播放地址返回的是错误页（{s}），地址可能已过期，失败将自动重新解析。', {'s': probe.summary});
        }
      }
      final audioOk = await player.open(
        playUrl,
        headers: c.headers.isEmpty ? null : c.headers,
        audioUrl: playAudioUrl,
        audioHeaders: c.audioHeaders.isEmpty ? null : c.audioHeaders,
        tlsVerify: tlsVerify,
        variant: variant,
        overrides: overrides,
        isLive: c.effectiveIsLive,
      );
      if (!stale()) await player.play();
      if (_attemptInFlightGen == gen) _attemptInFlightGen = null;
      // 先记诊断再判 stale：被看门狗/切台抢先的尝试也必须
      // 留下形态/耗时/audioOk，不能静默消失（真机降级
      // 360p 时 1080 尝试在诊断里毫无痕迹）。
      _diag.log('player-open',
          'gen=$gen name=${c.name} elapsedMs=${attemptWatch.elapsedMilliseconds} '
          'variant=${player.lastVariant} proxy=${player.lastProxyDescription} '
          'headers=${player.lastHeaderNames} '
          'audioPreset=${player.lastAudioPresetDiagnostic} '
          'audioAttach=${player.lastAudioAttachDiagnostic} '
          'audioIdentity=${player.lastAudioIdentityDiagnostic} audioOk=$audioOk '
          'rangeProxy=${player.lastRangeProxyUsed} '
          'stale=${stale()}');
      if (stale()) return;
      // 音轨挂载失败备选链（绝不静默无声）：直连重试（代理
      // 出口被拒时）→ 备选地址（另一声音格式/带声音合成流）
      // → 换 Innertube 客户端重解析 → 转交解析服务 → 如实
      // 报错带阶段诊断。每一级只试一次。
      final attachDiagnostic = player.lastAudioAttachDiagnostic;
      final failureDetail = [
        if (audioDiagnostic.isNotEmpty) audioDiagnostic,
        if (mergeDiagnostic.isNotEmpty) mergeDiagnostic,
        if (attachDiagnostic.isNotEmpty) attachDiagnostic,
      ].join('；');
      // 直播外挂音轨失败不入点播备选链（换客户端/下载合并/
      // 后端都会打断正在播的直播画面）：如实提示无声，
      // 出画失败归看门狗重解析。
      if (!audioOk && playAudioUrl.isNotEmpty && !c.effectiveIsLive) {
        if (variant == PlaybackVariant.normal &&
            player.lastProxyUsed &&
            !_audioVariantTried) {
          _audioVariantTried = true;
          _diag.log('audio-fallback', 'gen=$gen step=noProxy detail=$failureDetail');
          setState(() {
            _stage = PlaybackStage.connecting;
            _status = S.tr('声音轨加载失败，正在改走直连重试…');
          });
          await _selectChannel(c,
              keepRecovery: true, variant: PlaybackVariant.noProxy);
          return;
        }
        if (!_fallbackTried &&
            c.fallbackUrl.isNotEmpty &&
            !(c.fallbackUrl == playUrl && c.fallbackAudioUrl == playAudioUrl)) {
          await _tryFallbackChannel(c,
              status: S.tr('声音轨加载失败（{d}），正在改播备选地址…', {'d': failureDetail}));
          return;
        }
        final source = extractFirstUrl(_urlCtrl.text);
        final clientName =
            c.group.contains('·') ? c.group.split('·').last.trim() : '';
        if (!_audioAltClientTried &&
            clientName.isNotEmpty &&
            const YoutubeResolver().canHandle(source)) {
          _audioAltClientTried = true;
          _diag.log('audio-fallback',
              'gen=$gen step=altClient from=$clientName detail=$failureDetail');
          setState(() {
            _stage = PlaybackStage.connecting;
            _status =
                S.tr('声音轨加载失败（{d}），正在换 YouTube 客户端重新解析…', {'d': failureDetail});
          });
          _recovering = true;
          try {
            final resolved = await const YoutubeResolver()
                .resolveAlternateClient(source, clientName);
            if (stale()) return;
            if (resolved.channels.isNotEmpty) {
              setState(() => _channels = resolved.channels);
              // 新候选自带备选声音格式，允许再试一级备选地址
              // （本级已由 _audioAltClientTried 限一次，不循环）。
              _fallbackTried = false;
              await _selectChannel(resolved.channels.first, keepRecovery: true);
              return;
            }
          } catch (_) {
            // 换客户端也拿不到：落到解析服务/如实报错
          } finally {
            _recovering = false;
          }
          if (!mounted) return;
        }
        if (!_mergeTried) {
          // 双轨流式挂载失败兜底：下载双轨本地合并再播
          // （高清有声，不降清）；失败带诊断落到下一级。
          _mergeTried = true;
          _diag.log('audio-fallback', 'gen=$gen step=merge detail=$failureDetail');
          setState(() {
            _stage = PlaybackStage.buffering;
            _status = S.tr('双轨声音加载失败，正在下载合并后播放…');
          });
          final merged = await _prepareMergedPlayback(c, playUrl, playAudioUrl,
              alternateAudioUrl: alternateAudioUrl);
          if (stale()) return;
          if (merged.path != null) {
            await _selectChannel(
                c.copyWith(url: merged.path!, audioUrl: ''),
                keepRecovery: true);
            return;
          }
          mergeDiagnostic = merged.diagnostic;
        }
        if (!_audioBackendTried &&
            ParseBackend.configured &&
            source.startsWith('http')) {
          _audioBackendTried = true;
          _diag.log('audio-fallback', 'gen=$gen step=backend detail=$failureDetail');
          setState(() {
            _stage = PlaybackStage.connecting;
            _status = S.tr('声音轨加载失败（{d}），正在转交解析服务重试…', {'d': failureDetail});
          });
          _recovering = true;
          try {
            final resolved = await const RemoteParserResolver().resolve(source);
            if (stale()) return;
            if (resolved.channels.isNotEmpty) {
              setState(() => _channels = resolved.channels);
              _fallbackTried = false;
              await _selectChannel(resolved.channels.first, keepRecovery: true);
              return;
            }
          } catch (_) {
            // 解析服务也失败：落到如实报错
          } finally {
            _recovering = false;
          }
          if (!mounted) return;
        }
      }
      // 声音最终状态如实呈现并常驻：合并失败但外挂挂载成功
      // 也要说明走的是哪条路；全部失败明确说现在只有画面。
      if (!audioOk && playAudioUrl.isNotEmpty) {
        _diag.log('audio-terminal-failure', failureDetail);
        _audioWarning = S.tr(
            '现在只有画面、没有声音。{d}。已自动试过备选声音/客户端{backend}；'
            '请重新解析这条链接，或配置自建解析服务后自动转交处理。',
            {
              'd': failureDetail.isEmpty ? S.tr('声音轨加载失败') : failureDetail,
              'backend': ParseBackend.configured ? S.tr('/解析服务') : '',
            });
      } else if (mergeDiagnostic.isNotEmpty) {
        _audioWarning = S.tr('（{d}，已改用外挂声音轨播放）', {'d': mergeDiagnostic});
      }
      setState(() {
        _playing = true;
        _stage =
            _positionAdvanced ? PlaybackStage.playing : PlaybackStage.buffering;
        // 还没出画就只说缓冲中；位置推进后由位置监听改成
        // 「正在播放」（带声音警告）。音轨失败如实提示不等待。
        _status = (_positionAdvanced
                ? S.tr('正在播放「{name}」— 点画面出控制层，可全屏 / 截图 / 录像', {'name': c.name})
                : S.tr('缓冲中「{name}」…', {'name': c.name})) +
            (_audioWarning.isEmpty ? '' : ' $_audioWarning');
      });
      if (!audioOk && playAudioUrl.isNotEmpty) {
        _toast(S.tr('声音轨加载失败，现在只有画面；诊断见状态区'));
      } else if (_audioWarning.isNotEmpty) {
        _toast(_audioWarning);
      }
      _showControls();
      _pushBgState();
      // 直播切片缓冲：HLS 源在后台缓存最近分段，点「切片」截最近约 60 秒
      if (url.toLowerCase().contains('.m3u8')) {
        unawaited(_clipBuffer.start(url, headers: c.headers));
      } else {
        unawaited(_clipBuffer.stop());
      }
      // 断点续播：这个地址之前看过一半，直接跳回去；
      // 显式起始位置（清晰度切换/硬解切换保留进度）优先。
      // 直播不续播旧位置：旧 DVR 位置分片已过期，seek
      // 过去只会 EOF；直播永远从直播边缘播。
      final resume = c.effectiveIsLive
          ? 0
          : startPosition != null
              ? startPosition.inSeconds
              : PlayHistory.resumePosition(url);
      if (resume > 0) {
        await player.seek(Duration(seconds: resume));
        if (mounted) {
          _toast(S.tr('已从 {t} 继续播放',
              {'t': formatPlaybackTime(Duration(seconds: resume))}));
        }
      }
    } catch (e) {
      if (_attemptInFlightGen == gen) _attemptInFlightGen = null;
      _diag.log('select-terminal-failure',
          'gen=$gen name=${c.name} elapsedMs=${attemptWatch.elapsedMilliseconds} $e');
      if (stale()) return;
      _watchdogTimer?.cancel();
      _awaitingFirstFrame = false;
      setState(() {
        _playing = false;
        _stage = PlaybackStage.failed;
        _status = S.tr('连接播放服务器失败：{e}（地址失效或格式不支持时会出现）', {'e': '$e'});
      });
    }
  }

  /// 分离音视频源合并准备：MP4 配对（YouTube 合流）走
  /// MergedPlayback（含只重下声音/换备选声音格式重试）；
  /// HLS 独立音轨点播（X 等）走双路合流整文件下载到缓存。
  /// 直播返回 (null, '') 外挂音轨同播；失败返回
  /// (null, 阶段诊断)，调用方回退外挂音轨并如实呈现，
  /// 不死等、不吞原因。
  Future<({String? path, String diagnostic})> _prepareMergedPlayback(
      StreamChannel c, String playUrl, String playAudioUrl,
      {String alternateAudioUrl = ''}) async {
    void progress(String label, double? fraction) {
      if (!mounted) return;
      setState(() {
        _stage = PlaybackStage.buffering;
        _status = fraction == null
            ? label
            : S.tr('{label} {pct}%', {
                'label': label,
                'pct': '${(fraction * 100).round()}',
              });
      });
    }

    try {
      if (isHlsPlaylistUrl(playUrl) || isHlsPlaylistUrl(c.url)) {
        final source = isHlsPlaylistUrl(c.url) ? c.url : playUrl;
        if (await StreamDownloader.probeHlsIsLive(source, headers: c.headers)) {
          return (path: null, diagnostic: ''); // 直播外挂音轨同播
        }
        progress(S.tr('正在合并音视频（下载中）…'), null);
        final tmp = await AppData.temporary();
        final dir = Directory('${tmp.path}${Platform.pathSeparator}merged');
        if (!dir.existsSync()) dir.createSync(recursive: true);
        final file = await StreamDownloader.downloadHlsVod(
          url: source,
          headers: c.headers,
          dir: dir,
          fileName: '${MergedPlayback.cacheKeyFor(source, playAudioUrl)}.ts',
          onProgress: (stats) => progress(S.tr('正在合并音视频（下载中）…'), null),
        );
        return (path: file.path, diagnostic: '');
      }
      final path = await MergedPlayback.prepareMp4Pair(
        videoUrl: playUrl,
        audioUrl: playAudioUrl,
        alternateAudioUrl: alternateAudioUrl,
        headers: c.headers,
        audioHeaders: c.audioHeaders,
        onProgress: (stage, fraction) {
          final label = switch (stage) {
            'download-video' => S.tr('正在下载画面轨…'),
            'download-audio' => S.tr('正在下载声音轨…'),
            'download-audio-alt' => S.tr('首选声音轨失败，正在换备选声音格式下载…'),
            _ => S.tr('正在合并音视频…'),
          };
          progress(label, fraction);
        },
      );
      return (path: path, diagnostic: '');
    } on MergedPlaybackException catch (e) {
      return (path: null, diagnostic: e.diagnostic);
    } on StreamSourceException catch (e) {
      return (path: null, diagnostic: S.tr('合并播放失败：{m}', {'m': e.message}));
    } catch (e) {
      return (path: null, diagnostic: S.tr('合并播放失败：{e}', {'e': '$e'}));
    }
  }

  /// 播放看门狗：open 后每秒检查位置是否推进；10 秒没推进
  /// （黑屏一直缓冲）按阶段自动回退：限高重解析（YouTube）
  /// → 转交解析服务 → 如实报错停转圈。
  void _armWatchdog() {
    _watchdogTimer?.cancel();
    _watchdogTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || _positionAdvanced || _recovering) {
        if (_positionAdvanced) _watchdogTimer?.cancel();
        return;
      }
      final started = _openStartedAt;
      if (started == null) return;
      final source = extractFirstUrl(_urlCtrl.text);
      // 缓冲只认增长不认水位：卡在非零水位不动 = 连接已死
      final grew = bufferingGrew(
        prevBuffered: _watchdogPrevBuffered,
        buffered: _buffered,
        prevPct: _watchdogPrevPct,
        pct: _bufferingPct,
      );
      _watchdogPrevBuffered = _buffered;
      _watchdogPrevPct = _bufferingPct;
      final next = watchdogNextStage(
        stage: _fallbackStage,
        elapsed: DateTime.now().difference(started),
        positionAdvanced: _positionAdvanced,
        canLowerQuality: !(_selected?.effectiveIsLive ?? false) &&
            const YoutubeResolver().canHandle(source),
        backendConfigured: ParseBackend.configured,
        bufferingProgress: grew,
        openInFlight: _attemptInFlightGen != null,
        isLive: _selected?.effectiveIsLive ?? false,
        liveReResolveAvailable: !_liveReResolveTried &&
            source.startsWith('http'),
        buffered: _buffered,
        bufferingPct: _bufferingPct,
      );
      if (next == null) return;
      _diag.log('watchdog-fallback',
          'from=$_fallbackStage to=$next '
          'elapsedMs=${DateTime.now().difference(started).inMilliseconds} '
          'buffered=$_buffered pct=$_bufferingPct '
          'channel=${_selected?.name ?? '-'}');
      _watchdogTimer?.cancel();
      unawaited(_runWatchdogFallback(next, source));
    });
  }

  Future<void> _runWatchdogFallback(
      PlaybackFallbackStage stage, String source) async {
    if (!mounted || _recovering) return;
    final channel = _selected;
    _recovering = true;
    try {
      if (stage == PlaybackFallbackStage.liveReResolve) {
        // 直播旧清单超时不出画：先重解析拿新清单（后端
        // 转交排后面）。_reResolveLiveOnce 自管 _recovering。
        _fallbackStage = stage;
        _recovering = false;
        if (await _reResolveLiveOnce()) return;
        if (!mounted) return;
        await _runWatchdogFallback(
          ParseBackend.configured
              ? PlaybackFallbackStage.backend
              : PlaybackFallbackStage.giveUp,
          source,
        );
        return;
      }
      if (stage == PlaybackFallbackStage.lowerQuality) {
        setState(() {
          _stage = PlaybackStage.connecting;
          _status = S.tr('高清流一直缓冲不出画，正在改用低清晰度重试…');
        });
        try {
          final resolved =
              await const YoutubeResolver().resolveCapped(source, 480);
          if (!mounted) return;
          if (resolved.channels.isNotEmpty) {
            _diag.log('watchdog-lower-quality',
                'capped=480 channel=${resolved.channels.first.name} '
                'form=${resolved.channels.first.audioUrl.isEmpty ? 'single' : 'pair'}');
            setState(() => _channels = resolved.channels);
            await _selectChannel(resolved.channels.first,
                keepRecovery: true, stage: stage);
            return;
          }
          _diag.log('watchdog-lower-quality', 'capped=480 channels=0');
        } catch (e) {
          _diag.log('watchdog-lower-quality', 'capped=480 failed: $e');
          // 限高也拿不到：落到下一级（解析服务/如实报错）
        }
        if (!mounted) return;
        _fallbackStage = stage;
        _recovering = false;
        await _runWatchdogFallback(
          ParseBackend.configured
              ? PlaybackFallbackStage.backend
              : PlaybackFallbackStage.giveUp,
          source,
        );
        return;
      }
      if (stage == PlaybackFallbackStage.backend) {
        setState(() {
          _stage = PlaybackStage.connecting;
          _status = S.tr('App 内流一直缓冲不出画，正在转交解析服务重试…');
        });
        try {
          final resolved = await ResolvedStreamCache.instance.dedupe(
              source, () => const RemoteParserResolver().resolve(source));
          if (!mounted) return;
          if (resolved.channels.isNotEmpty) {
            // 恢复路径的成功也要入缓存，否则下次又从零撞运气
            unawaited(ResolvedStreamCache.instance.put(
                source,
                CachedResolvedStream(
                    channels: resolved.channels,
                    sourceUrl: resolved.sourceUrl,
                    diagnostics: resolved.diagnostics)));
            _diag.log('watchdog-backend',
                'channel=${resolved.channels.first.name}');
            setState(() => _channels = resolved.channels);
            await _selectChannel(resolved.channels.first,
                keepRecovery: true, stage: stage);
            return;
          }
          _diag.log('watchdog-backend', 'channels=0');
        } catch (e) {
          _diag.log('watchdog-backend', 'failed: $e');
          // 解析服务也失败：落到如实报错
        }
        if (!mounted) return;
        _fallbackStage = stage;
        _recovering = false;
        await _runWatchdogFallback(PlaybackFallbackStage.giveUp, source);
        return;
      }
      // 看门狗阶段日志里有 403：先换请求形态重试，不直接放弃
      final giveUpLog =
          formatMpvLogDiagnostic(_player?.recentLogLines ?? const []);
      if (channel != null &&
          isHttp403Error(giveUpLog) &&
          await _try403VariantRetry(channel)) {
        return;
      }
      // 探针通、mpv 缓冲不出画：本地中转拉取兜底一次
      // （IG/微博类 TLS 指纹/开放 Range 被拒形态）。
      if (channel != null &&
          !channel.effectiveIsLive &&
          !isHlsPlaylistUrl(channel.url) &&
          probeSupportsRangeProxyFallback(_lastProbe) &&
          !_repairTried.contains(RepairAction.rangeProxyRetry)) {
        _repairTried.add(RepairAction.rangeProxyRetry);
        _repairAttempts++;
        _repairOverrides = _repairOverrides
            .merge(const PlaybackOptionOverrides(useRangeProxy: true));
        _diag.log('watchdog-range-proxy', 'probe=${_lastProbe?.summary}');
        setState(() {
          _stage = PlaybackStage.connecting;
          _status = S.tr('播放器直连不出画，正在改走本地中转拉取重试…');
        });
        await _selectChannel(channel, keepRecovery: true);
        return;
      }
      // 格式识别失败且有备选合流配对：改播配对，不直接放弃
      if (channel != null &&
          isFormatError(giveUpLog) &&
          !_fallbackTried &&
          channel.fallbackUrl.isNotEmpty) {
        await _tryFallbackChannel(channel,
            status: S.tr('HLS 清单播放失败，正在改用合流配对重试…'));
        return;
      }
      // 播放最终失败：只有日志证明直链已死（403/404/410）
      // 才动缓存；缓冲不出画多为网络/出口瞬时问题，失效
      // 好缓存只会让下次被迫重解析、放大不稳定。
      if (source.startsWith('http')) {
        unawaited(ResolvedStreamCache.instance.notePlaybackFailure(source,
            streamDead: isStreamDeadError(giveUpLog)));
      }
      // giveUp：停转圈，如实报诊断（频道类型/主机/已试阶段
      // + mpv 真实日志 + Dart 直连探测，截图即可定位是
      // 播放器问题还是网络/代理问题）
      _awaitingFirstFrame = false;
      try {
        await _player?.pause();
      } catch (_) {}
      if (!mounted) return;
      final url = channel == null
          ? source
          : (channel.url.isEmpty ? source : channel.url);
      final host = Uri.tryParse(url)?.host ?? '-';
      final logDiag =
          formatMpvLogDiagnostic(_player?.recentLogLines ?? const []);
      final probe = await _probePlaybackUrl(url, channel?.headers,
          variant: _player?.lastVariant ?? PlaybackVariant.normal);
      _diag.log('watchdog-giveup', 'log=$logDiag probe=$probe');
      if (!mounted) return;
      setState(() {
        _playing = false;
        _buffering = false;
        _stage = PlaybackStage.failed;
        _status = S.tr(
            '播放失败：一直缓冲不出画（{type}，{host}）。已自动试过{stages}。'
            '多为网络到播放服务器太慢或地址被限速，换网络或稍后重试；'
            '配置自建解析服务后可自动转交处理。',
            {
              'type': channel?.hasSeparateAudio == true
                  ? S.tr('合流频道')
                  : (channel?.group.isNotEmpty == true
                      ? channel!.group
                      : S.tr('普通频道')),
              'host': host,
              'stages': _fallbackStage == PlaybackFallbackStage.primary
                  ? S.tr('原始流')
                  : S.tr('低清晰度/解析服务回退'),
            });
        final logPart =
            logDiag.isEmpty ? '' : ' ${S.tr('播放器日志：{log}', {'log': logDiag})}';
        _status = '$_status$logPart ${S.tr('地址探测：{probe}', {
              'probe': probe
            })}${_headerDiagSuffix()}';
      });
    } finally {
      _recovering = false;
    }
  }

  /// Dart 探测播放地址（分段请求 1KB）：区分「播放器
  /// 打不开」与「本机网络根本到不了 CDN（代理/防火墙）」。
  /// 出口与 mpv 同源（缺陷 8）：按 [variant] 走同一代理
  /// 决策，不再直连探一个 mpv 根本没走的出口误导诊断。
  /// 只报状态码/错误类别，不含完整签名地址。
  Future<String> _probePlaybackUrl(String url, Map<String, String>? headers,
      {PlaybackVariant variant = PlaybackVariant.normal}) async {
    final proxyUrl = await resolvePlaybackProxy(url, variant: variant);
    // 有界 Range 与开放式 Range 各探一次：mpv/ffmpeg 用开放式
    // （bytes=0-），部分 CDN 地址只认有界请求——两者结果不同
    // 即可定位是 Range 形态问题还是头/代理问题。
    Future<String> one(String range) async {
      final client = probeHttpClient(proxyUrl);
      try {
        final req = http.Request('GET', Uri.parse(url))
          ..headers.addAll({...?headers, 'Range': range});
        final res = await client.send(req).timeout(
              const Duration(seconds: 8),
            );
        // 只看状态行：收到首块即断开，不整包下载
        // 空响应体时 stream.first 抛 Bad state: No element，
        // 必须守卫（真机开放 Range 探针崩成 Bad state）。
        await res.stream
            .take(1)
            .timeout(const Duration(seconds: 2), onTimeout: (sink) {
          sink.close();
        }).drain<void>()
            .catchError((_) {});
        return 'HTTP ${res.statusCode}';
      } catch (e) {
        final s = '$e';
        return s.length > 60 ? '${s.substring(0, 60)}…' : s;
      } finally {
        client.close();
      }
    }

    final bounded = await one('bytes=0-1023');
    final open = await one('bytes=0-');
    return S.tr('有界 {a}，开放 {b}', {'a': bounded, 'b': open});
  }

  /// 直播清单过期/看门狗放弃后重解析一次：拿新清单从
  /// 直播边缘播，不带旧断点。无源链接（如 IPTV 直链）
  /// 如实留看门狗放弃文案，不假装恢复。
  Future<bool> _reResolveLiveOnce() async {
    final channel = _selected;
    if (_liveReResolveTried || _recovering || channel == null) return false;
    if (!channel.effectiveIsLive) return false;
    final source = _currentSourceUrl.isNotEmpty
        ? _currentSourceUrl
        : extractFirstUrl(_urlCtrl.text);
    if (!source.startsWith('http')) return false;
    _liveReResolveTried = true;
    _recovering = true;
    _diag.log('live-re-resolve', 'source=${Uri.tryParse(source)?.host}');
    setState(() {
      _stage = PlaybackStage.parsing;
      _status = S.tr('直播清单可能已过期，正在重新解析…');
    });
    try {
      final resolver = StreamResolvers.detect(source);
      final resolved = resolver == null
          ? null
          : await ResolvedStreamCache.instance
              .dedupe(source, () => resolver.resolve(source));
      if (!mounted) return false;
      if (resolved != null && resolved.channels.isNotEmpty) {
        unawaited(ResolvedStreamCache.instance.put(
            source,
            CachedResolvedStream(
                channels: resolved.channels,
                sourceUrl: resolved.sourceUrl,
                diagnostics: resolved.diagnostics)));
        setState(() {
          _channels = resolved.channels;
          _currentSourceUrl = source;
        });
        final matched = matchRestoredChannel(
            resolved.channels, channel.url, channel.name,
            qualityLabel: channel.qualityLabel);
        await _selectChannel(matched ?? resolved.channels.first,
            keepRecovery: true);
        return true;
      }
    } catch (e) {
      _diag.log('live-re-resolve-failed', '$e');
    } finally {
      _recovering = false;
    }
    return false;
  }

  /// 播放器报错处理：已经在播的只报诊断不打断；还没播起来时
  /// 依次自动试备选地址、重新解析（地址过期 403 的常见解法），
  /// 各一次；都失败把带诊断的失败原因写进状态栏供截图反馈。
  Future<void> _onPlayerError(String error) async {
    if (!mounted) return;
    if (_recovering) {
      // 恢复中途的错误不处理也要留诊断，否则失败链断档
      _diag.log('player-error-during-recovery', error);
      return;
    }
    final channel = _selected;
    if (channel == null || !_playing) return;
    final url = channel.url.isEmpty ? _urlCtrl.text.trim() : channel.url;
    if (_playbackStarted) {
      _diag.log('player-error-while-playing', error);
      if (isAudioDecodeError(error)) {
        // 三类源（外挂音轨/合一流/直连 MP4）都在约 60-70
        // 秒报解码错误，根因未定性：出错瞬间的位置/缓冲/
        // mpv 日志尾巴必须进诊断，下次真机才能区分上游
        // 断流、缓存边界还是解码器时间戳问题。
        final tail = (_player?.recentLogLines ?? const <String>[])
            .reversed
            .take(8)
            .toList()
            .reversed
            .map(redactUrlsInLog)
            .join(' | ');
        _diag.log('audio-decode-error-context',
            'channel=${channel.name} form=${channel.audioUrl.isEmpty ? 'single' : 'pair'} '
            'pos=$_position dur=$_duration buffered=$_buffered '
            'pct=$_bufferingPct mpvLog=$tail');
      }
      // 外挂音轨类错误不覆盖正在播放状态（画面在播是事实，
      // 声音问题走 _audioWarning 呈现）；其余错误先报横幅，
      // 位置继续推进时自动清除（见位置监听）。
      if (isEmptyExternalFileError(error)) {
        // 空外部文件名是清表残留的假错误，声音本身没事：
        // 只留诊断，不报警告、不覆盖正在播放状态。
        return;
      }
      if (channel.effectiveIsLive &&
          (isNetworkReadError(error) || isStreamDeadError(error))) {
        // 直播断流：看门狗重开直播边缘（降档质量），不报
        // 失败横幅；清单明确已死（403/410）直接重解析。
        if (_audioWarning.isEmpty) {
          _audioWarning = S.tr('播放中断，正在自动恢复；诊断见复制日志。');
          if (mounted) {
            setState(() => _status = '$_status $_audioWarning');
          }
        }
        if (isStreamDeadError(error)) unawaited(_reResolveLiveOnce());
        return;
      }
      if (isNetworkReadError(error) && !isLiveDuration(_duration)) {
        // 点播中途断流：播放器同位置自动恢复，不报播放
        // 失败横幅（X HLS 约 100 秒 ffurl_read 整集报废教训）。
        if (_audioWarning.isEmpty) {
          _audioWarning = S.tr('播放中断，正在自动恢复；诊断见复制日志。');
          _audioWarningAt = _position;
          if (mounted) {
            setState(() => _status = '$_status $_audioWarning');
          }
        }
        return;
      }
      if (isExternalAudioError(error) || isAudioDecodeError(error)) {
        // 画面在播但声音轨报错：常驻警告，不能静默无声。
        // 解码错误由播放器自动恢复重开（stallStatus 呈现
        // 进度），不报播放失败横幅。
        if (_audioWarning.isEmpty) {
          _audioWarning = isAudioDecodeError(error)
              ? S.tr('声音轨解码出错，正在自动恢复；诊断见复制日志。')
              : S.tr('声音轨加载失败，现在可能只有画面；诊断见复制日志。');
          if (isAudioDecodeError(error)) _audioWarningAt = _position;
          if (mounted) {
            setState(() => _status = '$_status $_audioWarning');
          }
        }
        return;
      }
      _failureBannerShown = true;
      setState(() => _status = formatPlaybackError(error,
          url: url,
          separateAudio: channel.hasSeparateAudio,
          group: channel.group));
      return;
    }
    // 直播还没出画：不走点播修复阶梯抢开（双开打断加载、
    // 重复旧清单）。清单已死立即重解析，其余等看门狗。
    final livePending = livePendingErrorAction(
        isLive: channel.effectiveIsLive,
        playbackStarted: _playbackStarted,
        streamDead: isStreamDeadError(error));
    if (livePending != LivePendingErrorAction.notLive) {
      _diag.log('player-error-live-pending',
          'action=$livePending error=$error');
      if (livePending == LivePendingErrorAction.reResolveNow) {
        unawaited(_reResolveLiveOnce());
      }
      return;
    }
    // 自动修复阶梯：分类 mpv 错误+日志，修正选项重试（≤3 次）。
    // TLS/403/重解析已有专用路径，只处理选项类修复。
    final failureKind = classifyMpvFailure(
        '$error\n${(_player?.recentLogLines ?? const []).join('\n')}');
    var repair = nextRepairAction(failureKind,
        tried: _repairTried, attempts: _repairAttempts);
    // 中转兜底只在探针证明单文件 206 时放行；不合条件
    // 跳过该级取下一动作，不无效重试。
    if (repair == RepairAction.rangeProxyRetry &&
        !probeSupportsRangeProxyFallback(_lastProbe)) {
      _repairTried.add(repair!);
      repair = nextRepairAction(failureKind,
          tried: _repairTried, attempts: _repairAttempts);
    }
    // 格式识别失败：换请求形态（极简头/直连）只试一次，
    // 试不动落到备选/重解析，不无效循环。
    if (repair == RepairAction.variantRetry) {
      _repairTried.add(repair!);
      _repairAttempts++;
      if (await _try403VariantRetry(channel)) return;
    }
    if (repair != null &&
        repair != RepairAction.tlsRetry &&
        repair != RepairAction.variantRetry &&
        repair != RepairAction.reResolve) {
      _repairTried.add(repair);
      _repairAttempts++;
      _diag.log('repair-retry',
          'kind=$failureKind action=$repair attempt=$_repairAttempts error=$error');
      _repairOverrides = _repairOverrides.merge(switch (repair) {
        RepairAction.unsafePlaylists =>
          const PlaybackOptionOverrides(loadUnsafePlaylists: true),
        RepairAction.forceHlsDemuxer =>
          const PlaybackOptionOverrides(forceHlsDemuxer: true),
        RepairAction.clearDemuxer =>
          const PlaybackOptionOverrides(forceHlsDemuxer: false),
        RepairAction.cacheOff =>
          const PlaybackOptionOverrides(cacheOnDisk: false),
        RepairAction.hwdecOff => const PlaybackOptionOverrides(hwdecOff: true),
        RepairAction.rangeProxyRetry =>
          const PlaybackOptionOverrides(useRangeProxy: true),
        _ => const PlaybackOptionOverrides(),
      });
      _recovering = true;
      setState(() {
        _stage = PlaybackStage.connecting;
        _status = S.tr('播放失败，正在自动修复重试（第 {n} 次：{a}）…', {
          'n': '$_repairAttempts',
          'a': switch (repair) {
            RepairAction.unsafePlaylists => S.tr('放行清单跨主机地址'),
            RepairAction.forceHlsDemuxer => S.tr('按 HLS 清单打开'),
            RepairAction.clearDemuxer => S.tr('清除清单格式强制'),
            RepairAction.cacheOff => S.tr('关闭磁盘缓存'),
            RepairAction.hwdecOff => S.tr('关闭硬件解码改软解'),
            RepairAction.rangeProxyRetry => S.tr('改走本地中转拉取'),
            _ => S.tr('修正播放选项'),
          },
        });
      });
      try {
        await _selectChannel(channel, keepRecovery: true);
      } finally {
        _recovering = false;
      }
      return;
    }
    // 容器格式识别失败（如 YouTube HLS 清单被误探成 mp4）：
    // 有备选流（同响应合流配对）就直接改播，绝不误判成
    // 证书问题去跳过校验重试。
    if (isFormatError(error) &&
        !_fallbackTried &&
        channel.fallbackUrl.isNotEmpty) {
      await _tryFallbackChannel(channel,
          status: S.tr('HLS 清单播放失败，正在改用合流配对重试…'));
      return;
    }
    // 证书校验失败：内置 CA 包仍救不回时，仅对本次播放跳过
    // 证书校验重试一次（下次选频道自动恢复校验），并如实提示。
    // 绝不全局静默关闭校验。
    if (!_tlsRetryTried && isTlsCertError(error)) {
      _tlsRetryTried = true;
      _recovering = true;
      setState(() {
        _stage = PlaybackStage.connecting;
        _status = S.tr('证书校验失败，正在仅对本次播放跳过证书校验重试…');
      });
      try {
        await _selectChannel(channel, keepRecovery: true, tlsVerify: false);
      } finally {
        _recovering = false;
      }
      return;
    }
    // CDN 403 但 Dart 直连探测能通：多为代理出口不同或播放头
    // 形态触发防盗链。依次换请求形态重试（去代理 -> 极简头），
    // 每种一次，仍失败再走备选地址/重新解析。
    if (isHttp403Error(error) && await _try403VariantRetry(channel)) {
      return;
    }
    if (!_fallbackTried && channel.fallbackUrl.isNotEmpty) {
      await _tryFallbackChannel(channel, status: S.tr('首选地址播放失败，正在自动改播备选地址…'));
      return;
    }
    final source = extractFirstUrl(_urlCtrl.text);
    if (source.startsWith('http')) {
      // 只有直链明确已死才动缓存（proven 还容忍一次）；
      // 解码/网络类瞬时错误保留好条目。
      unawaited(ResolvedStreamCache.instance.notePlaybackFailure(source,
          streamDead: isStreamDeadError(error)));
    }
    if (!_reResolveTried && source.startsWith('http')) {
      _reResolveTried = true;
      _recovering = true;
      setState(() {
        _stage = PlaybackStage.parsing;
        _status = S.tr('播放地址可能已过期，正在重新解析…');
      });
      try {
        final resolver = StreamResolvers.detect(source);
        final resolved = resolver == null
            ? null
            : await ResolvedStreamCache.instance
                .dedupe(source, () => resolver.resolve(source));
        if (!mounted) return;
        if (resolved != null && resolved.channels.isNotEmpty) {
          unawaited(ResolvedStreamCache.instance.put(
              source,
              CachedResolvedStream(
                  channels: resolved.channels,
                  sourceUrl: resolved.sourceUrl,
                  diagnostics: resolved.diagnostics)));
          setState(() {
            _channels = resolved.channels;
            _currentSourceUrl = source;
          });
          // 重解析后直链已变：按名字/档位匹配回原来那一集，
          // 断点用出错前位置（或历史断点），不跳回第一集重播。
          final matched = matchRestoredChannel(
              resolved.channels, channel.url, channel.name,
              qualityLabel: channel.qualityLabel);
          final resumeSec = _position.inSeconds > 0
              ? _position.inSeconds
              : PlayHistory.resumePosition(channel.url);
          await _selectChannel(matched ?? resolved.channels.first,
              keepRecovery: true,
              startPosition:
                  resumeSec > 0 ? Duration(seconds: resumeSec) : null);
          return;
        }
      } catch (_) {
        // 重新解析也失败：落到下面的诊断呈现，不吞原始播放错误
      } finally {
        _recovering = false;
      }
      if (!mounted) return;
    }
    final logDiag = formatMpvLogDiagnostic(_player?.recentLogLines ?? const []);
    _diag.log('player-terminal-failure', '$error log=$logDiag');
    setState(() {
      _playing = false;
      _stage = PlaybackStage.failed;
      _status = formatPlaybackError(error,
              url: url,
              separateAudio: channel.hasSeparateAudio,
              group: channel.group,
              stageNote: _tlsRetryTried
                  ? S.tr('（含跳过证书校验重试仍失败）')
                  : (isTlsCertError(error) ? S.tr('（已带内置 CA 证书包仍失败）') : '')) +
          (logDiag.isEmpty ? '' : ' ${S.tr('播放器日志：{log}', {'log': logDiag})}') +
          _headerDiagSuffix();
    });
  }

  /// 改播备选地址（备选是合流配对时带上声音轨）。
  Future<void> _tryFallbackChannel(StreamChannel channel,
      {required String status}) async {
    _diag.log('play-fallback',
        'from=${channel.name} form=${channel.audioUrl.isEmpty ? 'single' : 'pair'} '
        'toForm=${channel.fallbackAudioUrl.isEmpty ? 'single' : 'pair'} status=$status');
    _fallbackTried = true;
    _recovering = true;
    setState(() {
      _stage = PlaybackStage.connecting;
      _status = status;
    });
    try {
      await _selectChannel(
        StreamChannel(
          name: channel.name,
          url: channel.fallbackUrl,
          group: channel.group,
          logo: channel.logo,
          headers: channel.headers,
          audioUrl: channel.fallbackAudioUrl,
          audioHeaders: channel.headers,
          durationSec: channel.durationSec,
          qualityLabel: channel.qualityLabel,
        ),
        keepRecovery: true,
      );
    } finally {
      _recovering = false;
    }
  }

  /// 403 换形态重试：返回是否已发起重试。
  Future<bool> _try403VariantRetry(StreamChannel channel) async {
    final player = _player;
    if (player == null) return false;
    final next =
        next403Variant(proxyUsed: player.lastProxyUsed, tried: _variantsTried);
    if (next == null) return false;
    _variantsTried.add(next);
    _recovering = true;
    setState(() {
      _stage = PlaybackStage.connecting;
      _status = next == PlaybackVariant.noProxy
          ? S.tr('播放被服务器拒绝（403），正在改走直连重试…')
          : S.tr('播放被服务器拒绝（403），正在用极简请求头重试…');
    });
    try {
      await _selectChannel(channel, keepRecovery: true, variant: next);
    } finally {
      _recovering = false;
    }
    return true;
  }

  /// 头/代理诊断后缀（截图定位用，只含头名与代理来源主机）。
  String _headerDiagSuffix() {
    final player = _player;
    if (player == null) return '';
    return ' ${S.tr('请求形态：{d}', {
          'd': formatHeaderDiagnostic(
            headerNames: player.lastHeaderNames,
            proxyDescription: player.lastProxyDescription,
            variant: player.lastVariant,
          )
        })}';
  }

  /// 播放 / 暂停切换。暂停时仍可截图（定格画面更容易截到想要的帧）。
  /// _isPlaying 由播放器状态流驱动，这里只发指令不改状态，避免脱节。
  Future<void> _togglePlayPause() async {
    final player = _player;
    if (player == null || !_playing) return;
    try {
      if (_isPlaying) {
        await player.pause();
      } else {
        await player.play();
      }
    } catch (e) {
      _toast(S.tr('播放控制失败：{e}', {'e': '$e'}));
    }
    _showControls();
  }

  // —— 播放器控制层 ——

  /// 显示控制层；播放中 3 秒后自动隐藏，暂停时常显。
  void _showControls() {
    if (!mounted) return;
    setState(() {
      _controlsVisible = true;
      _position = _player?.position ?? _position;
    });
    _armHideTimer();
    // 回读实际解码方式供设置菜单显示（auto-safe 落点）
    unawaited(_player?.hwdecCurrent().then((v) {
      if (mounted && v.isNotEmpty && v != _hwdecCurrent) {
        setState(() => _hwdecCurrent = v);
      }
    }) ?? Future.value());
  }

  /// 共用进度条：已播/已缓冲双段，拖动显示目标时间，
  /// 拖动期间不自动隐藏控制层。
  Widget _buildSeekSlider() {
    return SliderTheme(
      data: SliderTheme.of(context).copyWith(
        trackHeight: 4,
        activeTrackColor: Theme.of(context).colorScheme.primary,
        secondaryActiveTrackColor: Colors.white54,
        inactiveTrackColor: Colors.white24,
        thumbShape:
            const RoundSliderThumbShape(enabledThumbRadius: 7),
        overlayShape:
            const RoundSliderOverlayShape(overlayRadius: 14),
      ),
      child: Slider(
        value: (_dragValue ??
                (_duration.inMilliseconds == 0
                    ? 0.0
                    : _position.inMilliseconds / _duration.inMilliseconds))
            .clamp(0.0, 1.0),
        secondaryTrackValue: bufferingFraction(
          buffered: _buffered,
          duration: _duration,
          percentage: 0,
        ),
        onChangeStart: (_) => _hideTimer?.cancel(),
        onChanged: (v) => setState(() => _dragValue = v),
        onChangeEnd: (v) async {
          setState(() => _dragValue = null);
          await _player?.seek(_duration * v);
          _showControls();
        },
      ),
    );
  }

  /// 清晰度选项：同组多档频道（qualityLabel）优先；
  /// YouTube 源提供限高重解析档位。保留当前进度。
  List<({String label, Future<void> Function() apply})> _qualityOptions() {
    final selected = _selected;
    if (selected == null) return const [];
    final sameGroup = _channels
        .where((c) =>
            c.group == selected.group &&
            c.qualityLabel.isNotEmpty &&
            !c.isPending)
        .toList();
    final labels = <String>{};
    final options = <({String label, Future<void> Function() apply})>[];
    for (final c in sameGroup) {
      if (!labels.add(c.qualityLabel)) continue;
      options.add((
        label: c.qualityLabel,
        apply: () async {
          final pos = _player?.position ?? _position;
          await _selectChannel(c, startPosition: pos);
        },
      ));
    }
    if (options.length > 1) return options;
    if (selected.effectiveIsLive && isHlsPlaylistUrl(selected.url)) {
      // 直播默认 480p 快速起播；切档只换选档上限重开同
      // 清单（不重解析、不 seek 旧位置，永远直播边缘）。
      return [
        for (final h in [720, 480, 360])
          (
            label: '${h}p',
            apply: () async {
              _liveMaxHeight = h;
              setState(() => _status = S.tr('正在切换到 {h}p…', {'h': '$h'}));
              await _selectChannel(selected, keepRecovery: true);
            },
          ),
      ];
    }
    final source = extractFirstUrl(_urlCtrl.text);
    if (const YoutubeResolver().canHandle(source)) {
      return [
        for (final h in [1080, 720, 480])
          (
            label: '${h}p',
            apply: () async {
              final pos = _player?.position ?? _position;
              setState(() => _status = S.tr('正在切换到 {h}p…', {'h': '$h'}));
              try {
                final resolved =
                    await const YoutubeResolver().resolveCapped(source, h);
                if (!mounted || resolved.channels.isEmpty) return;
                setState(() => _channels = resolved.channels);
                await _selectChannel(resolved.channels.first,
                    startPosition: pos);
              } catch (e) {
                if (mounted) {
                  setState(() => _status = S.tr('清晰度切换失败：{e}', {'e': '$e'}));
                }
              }
            },
          ),
      ];
    }
    return const [];
  }

  /// 硬解/软解手动切换：同频道重开保留进度。
  Future<void> _toggleHwdec() async {
    final channel = _selected;
    if (channel == null) return;
    _hwdecOffUser = !_hwdecOffUser;
    final pos = _player?.position ?? _position;
    _toast(_hwdecOffUser ? S.tr('已切换为软解') : S.tr('已切换为硬解（自动）'));
    await _selectChannel(channel,
        keepRecovery: true,
        startPosition: isLiveDuration(_duration) ? null : pos);
  }

  /// 音轨/字幕轨选择（真实轨列表，无轨如实说明）。
  Future<void> _showTrackMenu({required bool audio}) async {
    final player = _player;
    if (player == null) return;
    _hideTimer?.cancel();
    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) {
        final tiles = <Widget>[
          ListTile(
            title: Text(audio ? S.tr('音轨') : S.tr('字幕轨'),
                style: const TextStyle(fontWeight: FontWeight.bold)),
          ),
        ];
        if (audio) {
          final tracks = player.audioTracks;
          if (tracks.isEmpty) {
            tiles.add(ListTile(title: Text(S.tr('当前流没有可选音轨'))));
          }
          for (final t in tracks) {
            tiles.add(ListTile(
              leading: Icon(t.id == player.currentAudioTrackId
                  ? Icons.radio_button_checked
                  : Icons.radio_button_unchecked),
              title: Text(t.title?.isNotEmpty == true
                  ? t.title!
                  : (t.language?.isNotEmpty == true
                      ? t.language!
                      : S.tr('音轨 {id}', {'id': t.id}))),
              onTap: () async {
                await player.selectAudioTrack(t);
                if (ctx.mounted) Navigator.pop(ctx);
              },
            ));
          }
        } else {
          final tracks = player.subtitleTracks;
          tiles.add(ListTile(
            leading: Icon(player.currentSubtitleTrackId == 'no'
                ? Icons.radio_button_checked
                : Icons.radio_button_unchecked),
            title: Text(S.tr('关闭字幕')),
            onTap: () async {
              await player.disableSubtitles();
              if (ctx.mounted) Navigator.pop(ctx);
            },
          ));
          if (tracks.isEmpty) {
            tiles.add(ListTile(title: Text(S.tr('当前流没有字幕轨'))));
          }
          for (final t in tracks) {
            tiles.add(ListTile(
              leading: Icon(t.id == player.currentSubtitleTrackId
                  ? Icons.radio_button_checked
                  : Icons.radio_button_unchecked),
              title: Text(t.title?.isNotEmpty == true
                  ? t.title!
                  : (t.language?.isNotEmpty == true
                      ? t.language!
                      : S.tr('字幕 {id}', {'id': t.id}))),
              onTap: () async {
                await player.selectSubtitleTrack(t);
                if (ctx.mounted) Navigator.pop(ctx);
              },
            ));
          }
        }
        return SafeArea(
            child: Column(mainAxisSize: MainAxisSize.min, children: tiles));
      },
    );
    _showControls();
  }

  void _armHideTimer() {
    _hideTimer?.cancel();
    if (!_isPlaying) return;
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _isPlaying) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _toggleControls() {
    if (_controlsVisible) {
      _hideTimer?.cancel();
      setState(() => _controlsVisible = false);
    } else {
      _showControls();
    }
  }

  /// 双击快进/快退（仅点播）；直播流没有可跳的位置，直接忽略。
  Future<void> _seekBy(int seconds) async {
    final player = _player;
    if (player == null || !_playing || isLiveDuration(_duration)) return;
    var target = _position + Duration(seconds: seconds);
    if (target < Duration.zero) target = Duration.zero;
    if (target > _duration) target = _duration;
    await player.seek(target);
    setState(() => _position = target);
    _flash(seconds > 0 ? '+${seconds}s' : '${seconds}s');
    _showControls();
    _pushBgState();
  }

  /// 画面中央瞬时提示（手势反馈）；hold=true 时不自动消失（拖动中）。
  void _flash(String text, {bool hold = false}) {
    if (!mounted) return;
    setState(() => _seekFlash = text);
    _flashTimer?.cancel();
    if (!hold && text.isNotEmpty) {
      _flashTimer = Timer(const Duration(milliseconds: 700), () {
        if (mounted) setState(() => _seekFlash = '');
      });
    }
  }

  /// 上一/下一频道（首尾循环），复用点频道的完整流程（含录制拦截）。
  Future<void> _switchChannel(int delta) async {
    final current = _selected == null ? -1 : _channels.indexOf(_selected!);
    final next = nextChannelIndex(current, _channels.length, delta);
    if (next < 0) return;
    await _selectChannel(_channels[next]);
  }

  Future<void> _setRate(double rate) async {
    final player = _player;
    if (player == null) return;
    await player.setRate(rate);
    if (mounted) setState(() => _rate = rate);
    _showControls();
  }

  /// 全屏：同一页面内切换（不推新路由，避免双 Video 控件抢同一播放器）。
  /// 横屏 + 沉浸式；退出恢复竖屏与系统栏。返回键先退全屏再退页面。
  Future<void> _toggleFullscreen() async {
    await setDesktopFullScreen(!_fullscreen);
    if (_fullscreen) {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      await SystemChrome.setPreferredOrientations(DeviceOrientation.values);
      if (mounted) setState(() => _fullscreen = false);
    } else {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      // 竖屏短视频全屏保持竖屏，横屏才转横屏（抖音教训）
      await SystemChrome.setPreferredOrientations(
        isPortraitVideo(_videoWidth, _videoHeight)
            ? const [DeviceOrientation.portraitUp]
            : const [
                DeviceOrientation.landscapeLeft,
                DeviceOrientation.landscapeRight,
              ],
      );
      if (mounted) setState(() => _fullscreen = true);
    }
    _showControls();
  }

  // —— 睡眠定时（Pro，与熄屏播放同属听觉权益） ——

  void _setSleepTimer(int minutes) {
    _sleepTimer?.cancel();
    unawaited(_clipBuffer.stop());
    _sleepAtEnd = false;
    if (minutes <= 0) {
      setState(() => _sleepRemainSec = 0);
      return;
    }
    setState(() => _sleepRemainSec = minutes * 60);
    _sleepTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (_sleepRemainSec <= 1) {
        _sleepTimer?.cancel();
        unawaited(_clipBuffer.stop());
        setState(() => _sleepRemainSec = 0);
        _player?.pause();
        _toast(S.tr('睡眠定时到，已暂停播放'));
      } else {
        setState(() => _sleepRemainSec--);
      }
    });
    _toast(S.tr('{m} 分钟后自动暂停', {'m': '$minutes'}));
  }

  void _showSleepMenu() {
    if (!License.canBackgroundPlay) {
      _showBgUpgradeDialog();
      return;
    }
    final live = isLiveDuration(_duration);
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.bedtime_outlined),
              title: Text(S.tr('睡眠定时')),
              subtitle: Text(_sleepRemainSec > 0
                  ? S.tr('剩余 {t}', {
                      't':
                          formatPlaybackTime(Duration(seconds: _sleepRemainSec))
                    })
                  : _sleepAtEnd
                      ? S.tr('播完本集后暂停')
                      : S.tr('未开启')),
            ),
            for (final m in [15, 30, 60])
              ListTile(
                title: Text(S.tr('{m} 分钟后暂停', {'m': '$m'})),
                onTap: () {
                  Navigator.pop(ctx);
                  _setSleepTimer(m);
                },
              ),
            if (!live)
              ListTile(
                title: Text(S.tr('播完本集后暂停')),
                onTap: () {
                  Navigator.pop(ctx);
                  _sleepTimer?.cancel();
                  unawaited(_clipBuffer.stop());
                  setState(() {
                    _sleepRemainSec = 0;
                    _sleepAtEnd = true;
                  });
                  _toast(S.tr('播完本集后自动暂停'));
                },
              ),
            if (_sleepRemainSec > 0 || _sleepAtEnd)
              ListTile(
                title: Text(S.tr('取消定时')),
                onTap: () {
                  Navigator.pop(ctx);
                  _setSleepTimer(0);
                },
              ),
          ],
        ),
      ),
    );
    _showControls();
  }

  /// 免费版点了熄屏/睡眠相关入口：弹升级引导（与解析引导同款式）。
  void _showBgUpgradeDialog() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('注册版功能')),
        content: Text(
          '${S.tr('熄屏播放与睡眠定时属于解析会员（Pro）权益：熄屏/切后台不断声，通知栏与锁屏可控制。')}\n\n'
          '${S.tr('在「关于」页输入授权码即可解锁。')} ${S.tr('一次性买断 {p}', {
                'p': Pricing.buyoutShort
              })}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(S.tr('稍后')),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(ctx);
              Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const AboutPage()),
              );
            },
            child: Text(S.tr('去解锁')),
          ),
        ],
      ),
    );
  }

  /// 截图：从当前播放画面抓一帧 → 打水印 → 存相册 + 预览。
  Future<void> _saveScreenshot() async {
    final player = _player;
    if (player == null || !_playing) {
      _toast(S.tr('先点一个频道，等画面播出来再截图'));
      return;
    }
    _toast(S.tr('正在截取当前画面…'));
    try {
      final raw = await player.screenshot();
      if (raw == null) {
        _toast(S.tr('这一帧还没准备好，稍等一秒再试'));
        return;
      }
      final marked = await Watermark.apply(raw);
      if (!await Gal.hasAccess()) await Gal.requestAccess();
      final out = await AppData.tempFile(
        'sb_stream_${DateTime.now().millisecondsSinceEpoch}.png',
      );
      await out.writeAsBytes(marked);
      await Gal.putImage(out.path, album: 'ScreenBridge');
      if (!mounted) return;
      setState(() {
        _previewBytes = marked;
        _previewIsVideo = false;
        _resultPath = out.path;
        _mediaState = _MediaState.result;
      });
      _toast(S.tr('截图（含浅水印）已存到相册 ScreenBridge'));
      if (SaveLocation.isCustom) await SaveLocation.saveCopy(out.path);
    } catch (e) {
      _toast(S.tr('截图失败：{e}', {'e': '$e'}));
    }
  }

  Future<void> _startRecording() async {
    final channel = _selected;
    if (channel == null) {
      _toast(S.tr('先点一个频道'));
      return;
    }
    final block = channelFeatureBlockReason(channel, ChannelFeature.record);
    if (block != null) {
      _toast(block);
      return;
    }
    if (_recording) return;
    final url = channel.url.isEmpty ? _urlCtrl.text.trim() : channel.url;
    final recorder = HlsRecorder();
    _recorder = recorder;
    setState(() {
      _recording = true;
      _status = License.isPro
          ? S.tr('正在录制「{name}」…', {'name': channel.name})
          : S.tr('正在录制「{name}」…免费版 30 秒', {'name': channel.name});
      _stats = null;
      _resultPath = null;
    });
    // 免费版 30 秒自动停；注册版不限时
    if (!License.isPro) {
      _recordLimitTimer?.cancel();
      _recordLimitTimer = Timer(const Duration(seconds: 30), () {
        if (mounted) _toast(S.tr('免费版录像到 30 秒已停止；注册版不限时'));
        _stopRecording();
      });
    }
    try {
      final file = await recorder.start(url,
          headers: channel.headers,
          // 点播从当前播放点录（直播从直播边缘）
          startOffsetSec:
              isLiveDuration(_duration) ? 0 : _position.inSeconds.toDouble(),
          onProgress: (s) {
        if (!mounted) return;
        setState(() => _stats = s);
      });
      if (!mounted) return;
      // 录像没有现成缩略图：从播放器抓当前帧作为结果态预览
      Uint8List? thumb;
      try {
        thumb = await _player?.screenshot();
      } catch (_) {}
      if (!mounted) return;
      // 部分交付如实报（缺陷 2）：有分段被跳过/提前收尾时
      // 明确说已交付部分文件及缺失，不冒充完整录像。
      final finalStats = recorder.stats;
      setState(() {
        _stats = finalStats;
        _status = formatRecordingDoneStatus(finalStats,
            diagnostic: recorder.lastFailureDiagnostic);
        _resultPath = file.path;
        _previewIsVideo = true;
        if (thumb != null) _previewBytes = thumb;
        _mediaState = _MediaState.result;
      });
      await _saveToGallery(file);
    } on StreamSourceException catch (e) {
      if (!mounted) return;
      setState(() => _status = e.message);
    } catch (e) {
      if (!mounted) return;
      setState(() => _status = S.tr('录制失败：{e}', {'e': '$e'}));
    } finally {
      if (mounted) setState(() => _recording = false);
    }
  }

  Future<void> _stopRecording() async {
    _recordLimitTimer?.cancel();
    _recordLimitTimer = null;
    await _recorder?.stop();
    if (mounted) setState(() => _status = S.tr('正在收尾…'));
  }

  /// 直播切片（免费）：截取最近约 60 秒，进结果态走剪辑/分发。
  Future<void> _clipLastMinute() async {
    if (_clipping) return;
    final selected = _selected;
    if (selected != null) {
      final block = channelFeatureBlockReason(selected, ChannelFeature.clip);
      if (block != null) {
        _toast(block);
        return;
      }
    }
    if (!_clipBuffer.isRunning) {
      // 点播：从当前播放点开始录制截取（HLS 按分段跳点；
      // 非 HLS 如实说明用下载后剪辑，剪辑起始点已带入）。
      if (!isLiveDuration(_duration)) {
        _toast(S.tr('从 {t} 开始截取，录够后点停止',
            {'t': formatPlaybackTime(_position)}));
        await _startRecording();
        return;
      }
      _toast(S.tr('切片目前支持 HLS 直播源；这个源可用「录像」手动截取'));
      return;
    }
    setState(() => _clipping = true);
    try {
      final (file, seconds) = await _clipBuffer.clipLast(60);
      Uint8List? thumb;
      try {
        thumb = await _player?.screenshot();
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        _status = S.tr('已切片最近 {s} 秒', {'s': '${seconds.round()}'});
        _resultPath = file.path;
        _previewIsVideo = true;
        if (thumb != null) _previewBytes = thumb;
        _mediaState = _MediaState.result;
      });
      await _saveToGallery(file);
    } catch (e) {
      if (mounted) {
        _toast(e is StreamSourceException
            ? e.message
            : S.tr('切片失败：{e}', {'e': '$e'}));
      }
    } finally {
      if (mounted) setState(() => _clipping = false);
    }
  }

  ObsRelay? _obsRelay;
  bool _obsBusy = false;

  /// 一键交付 OBS：OBS 面板首行点按即起本地中继 + 自动复制
  /// 固定地址 + toast，不再弹对话框迷宫。已在交付时再点 =
  /// 原地换源到当前频道（地址不变）并重新复制地址；切台时
  /// 上游自动跟随（见 _selectChannel）。停止在常驻状态条。
  Future<void> _deliverToObs() async {
    if (_obsBusy) return;
    final channel = _selected;
    if (channel == null) {
      _toast(S.tr('先点一个频道'));
      return;
    }
    final url = channel.url.isEmpty ? _urlCtrl.text.trim() : channel.url;
    if (url.isEmpty) {
      _toast(S.tr('这个频道还没有可交付的源，先播放再点 OBS'));
      return;
    }
    _obsBusy = true;
    try {
      final existing = _obsRelay;
      if (existing != null) {
        final swapped = existing.sourceUrl != url;
        existing.swapSource(
            sourceUrl: url, headers: channel.headers, sourceName: channel.name);
        await Clipboard.setData(ClipboardData(text: existing.obsUrl));
        if (!mounted) return;
        setState(() {});
        _toast(swapped
            ? S.tr('OBS 交付已切换到「{name}」，地址不变，已复制', {'name': channel.name})
            : S.tr('OBS 地址已复制：{u}', {'u': existing.obsUrl}));
        return;
      }
      final relay = await ObsRelay.start(
          sourceUrl: url, headers: channel.headers, sourceName: channel.name);
      if (!mounted) {
        await relay.stop();
        return;
      }
      setState(() => _obsRelay = relay);
      await Clipboard.setData(ClipboardData(text: relay.obsUrl));
      if (!mounted) return;
      if (relay.portFallback) {
        _toast(relay.occupiedByOwnRelay
            ? S.tr('固定端口被旧的交付占用，已改用 {u}（已复制），OBS 里填这个地址', {'u': relay.obsUrl})
            : S.tr('固定端口 {p} 被占用，已改用 {u}（已复制），OBS 里填这个地址',
                {'p': '${ObsRelay.fixedPort}', 'u': relay.obsUrl}));
      } else {
        _toast(S
            .tr('OBS 地址已复制：{u}，在 OBS 添加媒体源粘贴即可，之后换频道不用改', {'u': relay.obsUrl}));
      }
    } catch (e) {
      if (mounted) _toast(S.tr('本地中继启动失败：{e}', {'e': '$e'}));
    } finally {
      _obsBusy = false;
    }
  }

  Future<void> _stopObsDelivery() async {
    final relay = _obsRelay;
    if (relay == null) return;
    setState(() => _obsRelay = null);
    await relay.stop();
    if (mounted) _toast(S.tr('已停止 OBS 交付'));
  }

  /// OBS 交付常驻状态条：交付中一直可见（不随捕获条隐藏），
  /// 显示当前源频道名 + 实际地址，可复制、可停止。
  Widget _buildObsStatusBar() {
    final relay = _obsRelay;
    if (relay == null) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final name = relay.sourceName.isEmpty ? S.tr('当前源') : relay.sourceName;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      child: Container(
        padding: const EdgeInsets.fromLTRB(10, 4, 4, 4),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLow,
          border: Border.all(color: scheme.outlineVariant),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            Icon(Icons.fiber_manual_record, size: 12, color: scheme.error),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                S.tr('OBS 交付中：{name} · {u}',
                        {'name': name, 'u': relay.obsUrl}) +
                    (relay.portFallback ? S.tr('（固定端口被占用）') : ''),
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12),
              ),
            ),
            IconButton(
              tooltip: S.tr('复制地址'),
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.copy, size: 18),
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: relay.obsUrl));
                if (mounted) {
                  _toast(S.tr('OBS 地址已复制：{u}', {'u': relay.obsUrl}));
                }
              },
            ),
            TextButton(
              onPressed: _stopObsDelivery,
              child: Text(S.tr('停止交付')),
            ),
          ],
        ),
      ),
    );
  }

  /// OBS 多选面板（东培 2026-12-21）：捕获条「OBS」点按打开，
  /// 第一行交付 OBS 本地中继（固定地址，点按即交付/换源+
  /// 复制，保持一键速度），下方官方平台推流（自己的直播间，
  /// 点平台进转推页并自动展开该平台推流地址指南）。原捕获条
  /// 「更多」里只有转推一项、与首页推流重复，已删除整格；
  /// 首页推流入口不变。交付中状态条照常。
  void _showObsSheet() {
    final delivering = _obsRelay != null;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
                maxHeight: MediaQuery.of(ctx).size.height * 0.85),
            child: ListView(
              shrinkWrap: true,
              children: [
                ListTile(
                  leading: Icon(delivering
                      ? Icons.cast_connected
                      : Icons.cast_outlined),
                  title: Text(delivering
                      ? S.tr('交付 OBS（交付中）')
                      : S.tr('交付 OBS（推荐）')),
                  subtitle: Text(delivering
                      ? S.tr('点按换源到当前频道并复制地址，OBS 地址不变')
                      : S.tr('本地中继固定地址 {u}，点按复制，OBS 媒体源填一次即可',
                          {'u': ObsRelay.fixedObsUrl})),
                  onTap: () {
                    Navigator.pop(ctx);
                    _deliverToObs();
                  },
                ),
                if (delivering)
                  ListTile(
                    leading: const Icon(Icons.stop_circle_outlined),
                    title: Text(S.tr('停止交付')),
                    subtitle: Text(S.tr('停止本地中继，OBS 画面随即中断')),
                    onTap: () {
                      Navigator.pop(ctx);
                      _stopObsDelivery();
                    },
                  ),
                const Divider(height: 1),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 2),
                  child: Text(
                    S.tr('官方平台推流（自己的直播间）'),
                    style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: cs.onSurfaceVariant),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                  child: Text(
                    S.tr(
                        '只用你自己账号的推流地址推流；推流码等同密码，不要分享给任何人，泄露后立即回后台重置。'),
                    style:
                        TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                ),
                for (final e in rtmpPushGuideEntries)
                  ListTile(
                    leading: const Icon(Icons.podcasts_outlined),
                    title: Text(S.tr(e.name)),
                    subtitle: Text(S.tr(e.example)),
                    trailing: const Icon(Icons.chevron_right, size: 18),
                    onTap: () {
                      Navigator.pop(ctx);
                      _openRelay(guideId: e.id);
                    },
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// 转推入口（注册版）：把当前解析的直播流推到用户自己的直播间。
  /// [guideId] 为 OBS 面板选的官方平台，进页自动展开其地址指南。
  void _openRelay({String? guideId}) {
    final channel = _selected;
    if (channel == null) {
      _toast(S.tr('先点一个频道'));
      return;
    }
    final block = channelFeatureBlockReason(channel, ChannelFeature.relay);
    if (block != null) {
      _toast(block);
      return;
    }
    final url = channel.url.isEmpty ? _urlCtrl.text.trim() : channel.url;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => LivePushPage.relay(
          sourceUrl: url,
          sourceHeaders: channel.headers,
          sourceName: channel.name,
          guideId: guideId,
          // 点播从当前播放点推（直播忽略偏移走直播边缘）
          startOffsetSec:
              isLiveDuration(_duration) ? 0 : _position.inSeconds.toDouble(),
        ),
      ),
    );
  }

  /// 按时间段定时录制（Pro）：任务列表持久化，到点自动开录、
  /// 到结束时间自动停，文件走手动录制同一保存管线（含独立
  /// 音轨双路合流）。App 必须保持运行——Android 无专用录制
  /// 前台服务、退后台可能被回收，Windows 需 App 开着，UI 明示。
  Future<void> _initSchedules() async {
    _schedules = await RecordScheduleStore.load();
    if (!mounted) return;
    setState(() {});
    _scheduleTimer?.cancel();
    _scheduleTimer =
        Timer.periodic(const Duration(seconds: 5), (_) => _tickSchedules());
    _tickSchedules();
  }

  Future<void> _tickSchedules() async {
    if (!mounted || _schedules.isEmpty) return;
    final now = DateTime.now();
    for (final item in [..._schedules]) {
      final action = scheduleAction(item,
          now: now, recordingBusy: _recording || _activeScheduleId != null);
      switch (action) {
        case ScheduleAction.none:
          break;
        case ScheduleAction.skipMissed:
          await _updateSchedule(item.copyWith(
              status: RecordScheduleStatus.skipped,
              note: S.tr('错过时间段（App 当时未运行），未录制')));
          _toast(S.tr('定时录制已错过：{name}', {'name': item.channelName}));
        case ScheduleAction.skipConflict:
          await _updateSchedule(item.copyWith(
              status: RecordScheduleStatus.skipped,
              note: S.tr('到点时已有录制在进行，跳过（同一时间只录一路）')));
          _toast(S.tr('定时录制跳过（正录制中）：{name}', {'name': item.channelName}));
        case ScheduleAction.start:
          await _startScheduled(item);
        case ScheduleAction.stop:
          await _stopRecording();
          _activeScheduleId = null;
          _setWakelock(false);
          // 部分交付如实记备注，不假装完整保存（缺陷 2）。
          final partial = _recorder?.hasPartialFailure ?? false;
          await _updateSchedule(item.copyWith(
              status: RecordScheduleStatus.done,
              note: partial
                  ? S.tr('已按计划录制，但部分分段缺失，交付的是部分文件（见状态栏）')
                  : S.tr('已按计划录制并保存')));
          _toast(partial
              ? S.tr('定时录制部分完成（有分段缺失）：{name}', {'name': item.channelName})
              : S.tr('定时录制完成：{name}', {'name': item.channelName}));
      }
    }
  }

  Future<void> _updateSchedule(RecordSchedule item) async {
    await RecordScheduleStore.upsert(item);
    if (!mounted) return;
    setState(() => _schedules = RecordScheduleStore.items);
  }

  Future<void> _startScheduled(RecordSchedule item) async {
    _activeScheduleId = item.id;
    await _updateSchedule(
        item.copyWith(status: RecordScheduleStatus.recording));
    final channel = StreamChannel(
      name: item.channelName,
      url: item.url,
      group: item.group,
      headers: item.headers,
    );
    setState(() => _status = S.tr('定时录制开始：{name}', {'name': item.channelName}));
    _toast(S.tr('定时录制开始：{name}', {'name': item.channelName}));
    await _selectChannel(channel, keepRecovery: true);
    if (!mounted) return;
    _setWakelock(true); // 录制期间防休眠（App 仍需保持运行）
    await _startRecording();
    if (!mounted) return;
    if (!_recording && _activeScheduleId == item.id) {
      // 开录即失败（源不可录/网络）：如实记失败，不假装在录
      _activeScheduleId = null;
      _setWakelock(false);
      await _updateSchedule(item.copyWith(
          status: RecordScheduleStatus.failed, note: S.tr('开录失败，见状态栏原因')));
    }
  }

  String _fmtScheduleTime(DateTime t) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${t.month}/${t.day} ${two(t.hour)}:${two(t.minute)}';
  }

  // 定时录制入口暂时收起，服务器版再启用：主界面不再有新建入口
  // （捕获条闹钟按钮、待执行横幅的「管理」均已移除），但引擎
  // _initSchedules/_tickSchedules 照常运行，已有任务仍会执行。
  // 重新启用时删掉下面这行 ignore 并恢复入口按钮。
  // ignore: unused_element
  void _showScheduleDialog() {
    if (!License.canScheduleRecord) {
      _toast(S.tr('定时录制是注册版功能'));
      return;
    }
    showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text(S.tr('定时录制')),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(S.tr(
                    '按时间段自动录制（设备本地时间）。请保持 App 运行：退后台或关 App 可能错过任务，错过会如实标记。')),
                const SizedBox(height: 10),
                if (_schedules.isEmpty)
                  Text(S.tr('暂无定时任务，点下方新建。'))
                else
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 300),
                    child: ListView(
                      shrinkWrap: true,
                      children: [
                        for (final item in _schedules)
                          ListTile(
                            dense: true,
                            leading: Icon(
                              switch (item.status) {
                                RecordScheduleStatus.pending => Icons.alarm,
                                RecordScheduleStatus.recording =>
                                  Icons.fiber_manual_record,
                                RecordScheduleStatus.done =>
                                  Icons.check_circle_outline,
                                RecordScheduleStatus.failed =>
                                  Icons.error_outline,
                                RecordScheduleStatus.skipped =>
                                  Icons.skip_next_outlined,
                                RecordScheduleStatus.cancelled =>
                                  Icons.cancel_outlined,
                              },
                              size: 18,
                            ),
                            title: Text(item.channelName,
                                maxLines: 1, overflow: TextOverflow.ellipsis),
                            subtitle: Text(
                                '${_fmtScheduleTime(item.startAt)} → ${_fmtScheduleTime(item.endAt)}'
                                '${item.note.isEmpty ? '' : '\n${item.note}'}'),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (item.status == RecordScheduleStatus.pending)
                                  IconButton(
                                    tooltip: S.tr('编辑'),
                                    icon: const Icon(Icons.edit_outlined,
                                        size: 18),
                                    onPressed: () async {
                                      await _showScheduleForm(existing: item);
                                      if (mounted) setS(() {});
                                    },
                                  ),
                                IconButton(
                                  tooltip: S.tr('删除'),
                                  icon: const Icon(Icons.delete_outline,
                                      size: 18),
                                  onPressed: () async {
                                    if (item.status ==
                                        RecordScheduleStatus.recording) {
                                      _toast(S.tr('录制中的任务不能删除'));
                                      return;
                                    }
                                    await RecordScheduleStore.remove(item.id);
                                    if (!mounted) return;
                                    setState(() =>
                                        _schedules = RecordScheduleStore.items);
                                    setS(() {});
                                  },
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx), child: Text(S.tr('关闭'))),
            FilledButton.icon(
              onPressed: () async {
                await _showScheduleForm();
                if (mounted) setS(() {});
              },
              icon: const Icon(Icons.alarm_add_outlined, size: 18),
              label: Text(S.tr('新建定时')),
            ),
          ],
        ),
      ),
    );
  }

  /// 新建/编辑定时任务：频道取当前选中频道（快照保存，
  /// 之后切频道不影响任务）；开始/结束用日期+时间选择器。
  Future<void> _showScheduleForm({RecordSchedule? existing}) async {
    final channel = _selected;
    if (existing == null && channel == null) {
      _toast(S.tr('先点一个频道，再设定时录制'));
      return;
    }
    if (existing == null && channel != null) {
      final block = channelFeatureBlockReason(channel, ChannelFeature.record);
      if (block != null) {
        _toast(block);
        return;
      }
    }
    var start =
        existing?.startAt ?? DateTime.now().add(const Duration(minutes: 5));
    var end = existing?.endAt ?? start.add(const Duration(minutes: 30));
    final name = existing?.channelName ?? channel!.name;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: Text(existing == null ? S.tr('新建定时录制') : S.tr('编辑定时录制')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(S.tr('频道：{name}', {'name': name})),
              const SizedBox(height: 12),
              Row(children: [
                Expanded(child: Text(S.tr('开始'))),
                TextButton(
                  onPressed: () async {
                    final picked = await _pickDateTime(start);
                    if (picked != null) setS(() => start = picked);
                  },
                  child: Text(_fmtScheduleTime(start)),
                ),
              ]),
              Row(children: [
                Expanded(child: Text(S.tr('结束'))),
                TextButton(
                  onPressed: () async {
                    final picked = await _pickDateTime(end);
                    if (picked != null) setS(() => end = picked);
                  },
                  child: Text(_fmtScheduleTime(end)),
                ),
              ]),
              const SizedBox(height: 8),
              Text(S.tr('同一时间只录一路；与已有任务重叠会被拦下。'),
                  style: Theme.of(ctx).textTheme.bodySmall),
            ],
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx), child: Text(S.tr('取消'))),
            FilledButton(
              onPressed: () async {
                final err = validateSchedule(
                    start: start, end: end, now: DateTime.now());
                if (err != null) {
                  _toast(switch (err) {
                    'end-not-after-start' => S.tr('结束时间必须晚于开始时间'),
                    'already-ended' => S.tr('结束时间已过去，请改到将来'),
                    _ => S.tr('单次定时最长 12 小时'),
                  });
                  return;
                }
                final item = RecordSchedule(
                  id: existing?.id ??
                      '${DateTime.now().millisecondsSinceEpoch}',
                  channelName: name,
                  url: existing?.url ??
                      (channel!.url.isEmpty
                          ? _urlCtrl.text.trim()
                          : channel.url),
                  headers: existing?.headers ?? channel!.headers,
                  group: existing?.group ?? channel!.group,
                  startAtMs: start.millisecondsSinceEpoch,
                  endAtMs: end.millisecondsSinceEpoch,
                );
                final conflict = scheduleConflict(item, _schedules);
                if (conflict != null) {
                  _toast(S.tr('与已有任务「{name}」时间重叠，同一时间只录一路',
                      {'name': conflict.channelName}));
                  return;
                }
                await _updateSchedule(item);
                if (!ctx.mounted) return;
                Navigator.pop(ctx);
                _toast(S.tr('已设定：{t} 开始录制「{name}」',
                    {'t': _fmtScheduleTime(start), 'name': name}));
              },
              child: Text(S.tr('保存')),
            ),
          ],
        ),
      ),
    );
  }

  Future<DateTime?> _pickDateTime(DateTime initial) async {
    final date = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime.now().subtract(const Duration(days: 1)),
      lastDate: DateTime.now().add(const Duration(days: 365)),
    );
    if (date == null || !mounted) return null;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(initial),
    );
    if (time == null) return null;
    return DateTime(date.year, date.month, date.day, time.hour, time.minute);
  }

  /// 解析结果整文件下载：直链文件直接完整下载到本机（不截图不录屏）；
  /// HLS 播放列表不是文件，如实引导走录像（同一条完整保存管线）。
  Future<void> _downloadChannel(StreamChannel c, {bool toCache = false}) async {
    if (c.isPending) {
      _toast(S.tr('先点选播放解析这一集，再下载'));
      return;
    }
    if (_downloading || _recording) return;
    // 合流双轨下载合并是注册版（Pro）功能：免费版如实
    // 引导，不产出无声文件冒充。普通单文件下载不受影响。
    if (c.hasSeparateAudio && !License.canMergedDownload) {
      _toast(S.tr('合流下载是注册版（Pro）功能：解锁后可把画面与声音合并保存为带声音的文件'));
      return;
    }
    final block = channelFeatureBlockReason(c, ChannelFeature.download);
    if (block != null) {
      _toast(block);
      return;
    }
    if (c.url.isEmpty) {
      _toast(S.tr('这个频道没有可下载的地址'));
      return;
    }
    // HLS 点播（含 X 独立音轨）走双路合流管线整文件下载，
    // 不再赶去录像；直播在下载管线里如实拒绝并引导录像。
    // 安全限制：首次整文件下载前做一次合规确认，确认后记住（对所有
    // 用户一致，与付费无关，见 DownloadGuard 的设计说明）
    if (DownloadGuard.needsConsent(DownloadGuard.consented)) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(S.tr('保存解析文件前先确认')),
          content: Text(S.tr(
            '整文件下载会把解析到的原始文件完整存到本机。请只下载你有权保存的内容（自己账号的、公开授权的，或供个人时移观看的），不要批量下载、传播或用于商业用途。\n\n会员、付费与 DRM 保护的内容，解析器不会提供下载，本工具也不会绕过。',
          )),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(S.tr('取消')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(S.tr('确认并下载')),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
      await DownloadGuard.grant();
    }
    if (!mounted) return;
    // 每日量上限（安全向，对所有人一致）：到顶如实说明，明天恢复
    if (DownloadQuota.exhausted) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(S.tr('今日下载量已达安全上限')),
          content: Text(S.tr(
            '今日已完成 {c} 个文件、约 {gb} GB。为防止批量滥用，整文件下载设有每日安全上限（对所有人一致，与付费无关），明天自动恢复。',
            {
              'c': '${DownloadQuota.countToday}',
              'gb': (DownloadQuota.bytesToday / 1073741824).toStringAsFixed(1),
            },
          )),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(S.tr('知道了')),
            ),
          ],
        ),
      );
      return;
    }
    final progress = ValueNotifier<double>(-1);
    final progressLabel = ValueNotifier<String>(S.tr('下载中…'));
    final client = http.Client();
    final hlsRecorder = HlsRecorder();
    _dlCancelled = false;
    var dialogOpen = true;
    setState(() => _downloading = true);
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('正在下载「{name}」', {'name': c.name})),
        content: ValueListenableBuilder<double>(
          valueListenable: progress,
          builder: (_, value, __) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              LinearProgressIndicator(value: value < 0 ? null : value),
              const SizedBox(height: 12),
              ValueListenableBuilder<String>(
                valueListenable: progressLabel,
                builder: (_, label, __) => Text(value < 0
                    ? label
                    : '$label ${(value * 100).round()}%'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              _dlCancelled = true;
              dialogOpen = false;
              client.close();
              unawaited(hlsRecorder.stop());
              Navigator.of(ctx).pop();
            },
            child: Text(S.tr('取消')),
          ),
        ],
      ),
    );
    try {
      final dir = toCache
          ? await MediaCache.cacheDir()
          : await StreamDownloader.downloadDir();
      final file = c.hasSeparateAudio &&
              !StreamDownloader.isPlaylistUrl(c.url)
          ? await StreamDownloader.downloadMergedPair(
              channel: c,
              dir: dir,
              client: client,
              onProgress: (stage, value) {
                progress.value = value;
                progressLabel.value = switch (stage) {
                  'download-video' => S.tr('正在下载画面轨…'),
                  'download-audio' => S.tr('正在下载声音轨…'),
                  'download-audio-alt' =>
                    S.tr('首选声音轨失败，正在换备选声音格式下载…'),
                  _ => S.tr('正在合并音视频…'),
                };
              },
            )
          : StreamDownloader.routeFor(c.url) == DownloadRoute.hlsVod
              ? await StreamDownloader.downloadHlsVod(
              url: c.url,
              headers: c.headers,
              dir: dir,
              fileName: StreamDownloader.fileNameFor(c),
              recorder: hlsRecorder,
              isCancelled: () => _dlCancelled,
            )
          : await StreamDownloader.downloadFile(
              url: c.url,
              headers: c.headers,
              dir: dir,
              fileName: StreamDownloader.fileNameFor(c),
              client: client,
              onProgress: (r, t) {
                if (t > 0) progress.value = (r / t).clamp(0.0, 1.0);
              },
            );
      if (!mounted) return;
      if (dialogOpen) {
        dialogOpen = false;
        Navigator.of(context).pop();
      }
      // 下载成功（取消/失败不占额度）才记账；HLS 部分
      // 交付同样记账（文件已交付），但状态必须如实标 partial。
      await DownloadQuota.record(await file.length());
      final partialNote = formatPartialDeliveryNote(hlsRecorder.stats,
          diagnostic: hlsRecorder.lastFailureDiagnostic);
      if (toCache) {
        await MediaCache.register(
          key: cacheKeyFor(
              sourceUrl: _currentSourceUrl, name: c.name, url: c.url),
          name: c.name,
          file: file,
          sourceUrl: _currentSourceUrl,
        );
        _toast(S.tr('已缓存到离线文件夹，断网也能播：{p}', {'p': file.path}));
      } else {
        await _finishDownload(file, partialNote: partialNote);
      }
      if (!mounted) return;
      // 下载完直接进结果态：可继续全屏/分享/剪辑，用的是原始文件
      Uint8List? thumb;
      if (_selected == c) {
        try {
          thumb = await _player?.screenshot();
        } catch (_) {}
      }
      if (!mounted) return;
      setState(() {
        _resultPath = file.path;
        _previewIsVideo = true;
        if (thumb != null) _previewBytes = thumb;
        _mediaState = _MediaState.result;
        _status = toCache
            ? S.tr('缓存完成，断网也能播')
            : partialNote.isEmpty
            ? S.tr('下载完成')
            : S.tr(
                '下载部分完成：{note}（文件：{p}）', {'note': partialNote, 'p': file.path});
      });
    } on StreamSourceException catch (e) {
      if (!mounted) return;
      if (dialogOpen) {
        dialogOpen = false;
        Navigator.of(context).pop();
      }
      if (!_dlCancelled) {
        _toast(e is MergedPlaybackException ? e.diagnostic : e.message);
      }
    } finally {
      progress.dispose();
      progressLabel.dispose();
      if (mounted) setState(() => _downloading = false);
    }
  }

  /// 下载收尾：视频进相册（与录像一致），其他文件留下载目录并亮路径；
  /// 自定义保存目录（注册版）同样存一份。
  Future<void> _finishDownload(File file, {String partialNote = ''}) async {
    final ext = file.path.split('.').last.toLowerCase();
    if (ext == 'mp4' || ext == 'mov' || ext == 'mkv') {
      try {
        if (!await Gal.hasAccess()) await Gal.requestAccess();
        await Gal.putVideo(file.path, album: 'ScreenBridge');
        // partial 不说「完整保存」（缺陷 2）。
        _toast(partialNote.isEmpty
            ? S.tr('已完整保存到相册 ScreenBridge')
            : S.tr('部分文件已保存到相册 ScreenBridge：{note}', {'note': partialNote}));
      } catch (_) {
        _toast(S.tr('文件已保存到 {p}', {'p': file.path}));
      }
    } else {
      _toast(S.tr('文件已保存到 {p}', {'p': file.path}));
    }
    if (SaveLocation.isCustom) await SaveLocation.saveCopy(file.path);
  }

  Future<void> _saveToGallery(File file) async {
    try {
      if (!await Gal.hasAccess()) await Gal.requestAccess();
      await Gal.putVideo(file.path, album: 'ScreenBridge');
      if (mounted) _toast(S.tr('录像已保存到相册 ScreenBridge'));
    } catch (_) {
      final dir = await AppData.documents();
      final copy = await file.copy(
          '${dir.path}/stream_${DateTime.now().millisecondsSinceEpoch}.ts');
      if (mounted) {
        setState(() => _resultPath = copy.path);
        _toast(S.tr('相册不支持 .ts，已保存到应用目录'));
      }
    }
    // 自定义目录（注册版）也存一份
    if (SaveLocation.isCustom) await SaveLocation.saveCopy(file.path);
  }

  /// 结果态 → 回到播放态。
  void _backToPlayer() {
    if (!mounted) return;
    setState(() => _mediaState = _MediaState.player);
  }

  /// 结果态全屏：图片用内置查看器，录像用系统播放器。
  Future<void> _fullscreenResult() async {
    final path = _resultPath;
    if (path == null) return;
    if (_previewIsVideo) {
      await AdbBridge().openExternal(path);
    } else if (_previewBytes != null) {
      if (!mounted) return;
      FullscreenViewer.show(context, _previewBytes!, title: S.tr('截图'));
    }
  }

  /// 免费版贴了注册版来源链接：弹升级引导。
  void _showUpgradeDialog() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(S.tr('注册版功能')),
        content: Text(
          '${S.tr('流媒体平台与网盘解析属于注册版功能。个人免费版可正常使用直连截图/录屏与 M3U 源流。')}\n\n'
          '${S.tr('在「关于」页输入授权码即可解锁。')} ${S.tr('一次性买断 {p}', {
                'p': Pricing.buyoutShort
              })}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(S.tr('稍后')),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(ctx);
              Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const AboutPage()),
              );
            },
            child: Text(S.tr('去解锁')),
          ),
        ],
      ),
    );
  }

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  // -------------------------------------------------------------------------
  // UI
  // -------------------------------------------------------------------------

  /// 单窗口：播放态与结果态共用同一个画面区，互斥切换。
  /// 播放态是完整播放器：点画面出/收控制层（播放暂停、上下频道、
  /// 进度、倍速、全屏），双击左右半屏快退/快进 10 秒（点播）。
  /// 截图/录像等捕获动作在窗口下方常驻，不占用画面。
  /// 当前缓冲比例（0–1），不可测为 null。
  double? get _bufferFraction => bufferingFraction(
        buffered: _buffered,
        duration: _duration,
        percentage: _bufferingPct,
      );

  /// 状态区阶梯引导：解析 → 连接 → 缓冲 → 播放 四段点位 +
  /// 总进度条（缓冲段按真实缓冲比例推进，其余段动画指示）。
  /// 失败时整排置灰，失败原因在上方状态文本如实说明。
  Widget _buildStageGuide() {
    final failed = _stage == PlaybackStage.failed;
    final step = stageStepIndex(_stage);
    final labels = [
      S.tr('解析链接'),
      S.tr('连接服务器'),
      S.tr('缓冲'),
      S.tr('播放'),
    ];
    final frac = _bufferFraction;
    final progress = stageProgress(_stage, buffering: frac);
    final primary = Theme.of(context).colorScheme.primary;
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              for (var i = 0; i < labels.length; i++) ...[
                if (i > 0)
                  Expanded(
                    child: Container(
                      height: 2,
                      margin: const EdgeInsets.symmetric(horizontal: 4),
                      color: (!failed && step > i - 1) ? primary : muted,
                    ),
                  ),
                Icon(
                  failed
                      ? Icons.error_outline
                      : (step > i
                          ? Icons.check_circle
                          : (step == i
                              ? Icons.radio_button_checked
                              : Icons.radio_button_unchecked)),
                  size: 14,
                  color: (!failed && step >= i) ? primary : muted,
                ),
                const SizedBox(width: 3),
                // 标签固有宽度不伸缩：剩余空间全给连接线，
                // 首步贴左、末步贴右，与播放器等宽对齐。
                Text(
                  labels[i],
                  maxLines: 1,
                  softWrap: false,
                  style: TextStyle(
                    fontSize: 11,
                    color: (!failed && step >= i) ? primary : muted,
                    fontWeight: step == i ? FontWeight.bold : FontWeight.normal,
                  ),
                ),
              ],
              if (_stage == PlaybackStage.buffering && frac != null) ...[
                const SizedBox(width: 8),
                Text('${(frac * 100).round()}%',
                    style: TextStyle(fontSize: 11, color: primary)),
              ],
            ],
          ),
          const SizedBox(height: 5),
          LinearProgressIndicator(
            value: failed ? 0 : progress,
            minHeight: 3,
            borderRadius: BorderRadius.circular(2),
            color: failed ? Theme.of(context).colorScheme.error : primary,
            // 轨道要看得见：浅色主题下 surfaceContainerHighest
            // 近乎隐形，已填部分看起来像一条更短的错位条。
            backgroundColor: muted.withValues(alpha: 0.25),
          ),
        ],
      ),
    );
  }

  /// 播放器内缓冲指示：转圈 + 进度条 + 百分比（可测时）。
  Widget _buildBufferingIndicator() {
    final frac = _bufferFraction;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
      decoration: BoxDecoration(
        color: Colors.black54,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(color: Colors.white),
          const SizedBox(height: 10),
          SizedBox(
            width: 180,
            child: LinearProgressIndicator(
              value: frac,
              minHeight: 4,
              color: Colors.white,
              backgroundColor: Colors.white24,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            frac == null
                ? S.tr('缓冲中…')
                : S.tr('缓冲中 {p}%', {'p': '${(frac * 100).round()}'}),
            style: const TextStyle(color: Colors.white, fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _buildMediaWindow({bool fullscreen = false, double? maxHeight}) {
    final controller = _controller;
    final isResult = _mediaState == _MediaState.result;

    // 画面本体：结果态显示刚存下的图/录像首帧，否则显示实时播放
    Widget screen;
    if (isResult) {
      screen = _previewBytes != null
          ? GestureDetector(
              onTap: _fullscreenResult,
              child: Image.memory(_previewBytes!, fit: BoxFit.contain),
            )
          : Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    _previewIsVideo
                        ? Icons.movie_outlined
                        : Icons.image_outlined,
                    size: 48,
                    color: Theme.of(context).disabledColor,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    _previewIsVideo
                        ? S.tr('录像已保存 · 点分享发送')
                        : S.tr('截图已保存 · 点分享发送'),
                    style: TextStyle(color: Theme.of(context).disabledColor),
                  ),
                ],
              ),
            );
    } else {
      screen = controller == null
          ? const Center(child: CircularProgressIndicator())
          : _playing
              ? Video(
                  controller: controller, controls: null, fit: BoxFit.contain)
              : Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.live_tv,
                          size: 48, color: Theme.of(context).disabledColor),
                      const SizedBox(height: 8),
                      Text(
                        S.tr('点下方频道，画面会在这里播放'),
                        style:
                            TextStyle(color: Theme.of(context).disabledColor),
                      ),
                    ],
                  ),
                );
    }

    final showOverlay =
        !isResult && _playing && (_controlsVisible || !_isPlaying);

    final stack = Stack(
      alignment: Alignment.center,
      fit: StackFit.expand,
      children: [
        Container(color: Colors.black, child: screen),
        // 手势层（仅播放态）：单击出/收控制层，双击左右半屏快退/快进，
        // 长按 2 倍速，横滑调进度，右侧竖滑音量、左侧竖滑亮度。
        // 左右分界按画面实际宽度算（双栏大屏时画面不是整屏宽）。
        if (!isResult && _playing)
          Positioned.fill(
            child: LayoutBuilder(
              builder: (_, constraints) => GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _toggleControls,
                onDoubleTapDown: (details) {
                  _seekBy(details.localPosition.dx < constraints.maxWidth / 2
                      ? -10
                      : 10);
                },
                onLongPressStart: (_) {
                  if (!_isPlaying) return;
                  _rateBeforeLongPress = _rate;
                  _player?.setRate(2.0);
                  _flash('2.0x');
                },
                onLongPressEnd: (_) {
                  _player?.setRate(_rateBeforeLongPress);
                  _flash('${_rateBeforeLongPress}x');
                },
                onHorizontalDragStart: (_) {
                  _dragSeekDelta = 0;
                },
                onHorizontalDragUpdate: (details) {
                  if (isLiveDuration(_duration)) return;
                  // 整宽滑动 ≈ 3 分钟（短视频按时长比例）
                  final scale = (_duration.inSeconds.clamp(0, 180)) /
                      constraints.maxWidth;
                  _dragSeekDelta += details.delta.dx * scale;
                  final target =
                      _position + Duration(seconds: _dragSeekDelta.round());
                  _flash(
                      '${_dragSeekDelta >= 0 ? '+' : ''}${_dragSeekDelta.round()}s · ${formatPlaybackTime(target)}',
                      hold: true);
                },
                onHorizontalDragEnd: (_) {
                  if (_dragSeekDelta.abs() >= 1) {
                    _seekBy(_dragSeekDelta.round());
                  } else {
                    _flash('');
                  }
                  _dragSeekDelta = 0;
                },
                onVerticalDragUpdate: (details) async {
                  final rightHalf =
                      details.localPosition.dx >= constraints.maxWidth / 2;
                  final step = -details.delta.dy / constraints.maxHeight;
                  if (rightHalf) {
                    _volume = (_volume + step * 100).clamp(0, 100);
                    _player?.setVolume(_volume);
                    _flash('${S.tr('音量')} ${_volume.round()}%', hold: true);
                  } else {
                    _brightness ??= await ScreenBrightness.instance.application;
                    _brightness = ((_brightness ?? 0.5) + step).clamp(0.0, 1.0);
                    await ScreenBrightness.instance
                        .setApplicationScreenBrightness(_brightness!);
                    _flash('${S.tr('亮度')} ${(_brightness! * 100).round()}%',
                        hold: true);
                  }
                },
                onVerticalDragEnd: (_) => _flash(''),
              ),
            ),
          ),
        // 缓冲指示：转圈 + 缓冲进度条（可测显示百分比，
        // 不可测显示动画不确定进度，不编造数字）
        if (!isResult && _playing && _buffering)
          Center(child: _buildBufferingIndicator()),
        // 双击快进/快退的瞬时提示
        if (_seekFlash.isNotEmpty)
          Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: BoxDecoration(
                color: Colors.black54,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(_seekFlash,
                  style: const TextStyle(color: Colors.white, fontSize: 18)),
            ),
          ),
        // 常驻进度条（控制层隐藏时）：当前/总时长 + 可拖
        // 进度（已缓冲段）——定位截取/推流点不用先唤出
        // 控制层。直播不画假进度。
        if (!isResult && _playing && !showOverlay && !isLiveDuration(_duration))
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: Container(
              color: Colors.black45,
              padding: const EdgeInsets.fromLTRB(10, 0, 10, 0),
              child: Row(
                children: [
                  Text(
                    '${formatPlaybackTime(_dragValue != null ? _duration * _dragValue! : (_position > _duration ? _duration : _position))} / ${formatPlaybackTime(_duration)}',
                    style: const TextStyle(color: Colors.white, fontSize: 11),
                  ),
                  Expanded(child: _buildSeekSlider()),
                ],
              ),
            ),
          ),
        // 常驻全屏按钮：控制层自动隐藏后全屏入口不能消失
        if (!isResult && _playing && !showOverlay)
          Positioned(
            right: 4,
            bottom: isLiveDuration(_duration) ? 4 : 36,
            child: IconButton(
              tooltip: fullscreen ? S.tr('退出全屏') : S.tr('全屏'),
              onPressed: _toggleFullscreen,
              icon: Icon(
                  fullscreen ? Icons.fullscreen_exit : Icons.fullscreen,
                  color: Colors.white,
                  size: 24),
              style: IconButton.styleFrom(backgroundColor: Colors.black45),
            ),
          ),
        // 播放器控制层
        if (showOverlay) _buildPlayerOverlay(fullscreen: fullscreen),
        // 结果态控制条：全屏 / 分享 / 保存 / 剪辑 / 编辑 / 返回播放
        if (isResult && _resultPath != null) _buildResultBar(),
      ],
    );

    // Windows 鼠标悬停出控制层（移动端无 hover 不受影响）
    final hoverStack = MouseRegion(
      onEnter: (_) {
        if (_playing && !_controlsVisible) _showControls();
      },
      onHover: (_) {
        if (_playing && !_controlsVisible) _showControls();
      },
      child: stack,
    );
    if (fullscreen) return hoverStack;
    return Card(
      margin: const EdgeInsets.fromLTRB(_hPad, 6, _hPad, 0),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          // 小屏由 build 按可用高度传入上限，保证播放器+动作条+频道
          // 列表同屏；大屏/默认仍为屏高 52%。
          maxHeight: maxHeight ?? MediaQuery.sizeOf(context).height * 0.52,
        ),
        child: AspectRatio(aspectRatio: playerWindowAspect(_videoWidth, _videoHeight), child: stack),
      ),
    );
  }

  /// 播放器控制层：顶栏（频道名/直播标）+ 中央（上下频道/播放暂停）
  /// + 底栏（进度/时间/倍速/全屏）。全屏时顶栏多一个截图按钮，
  /// 看到好画面不用先退全屏就能抓帧。
  Widget _buildPlayerOverlay({required bool fullscreen}) {
    final live = isLiveDuration(_duration);
    final multi = _channels.length > 1;
    return Stack(
      fit: StackFit.expand,
      children: [
        // 顶栏
        Positioned(
          left: 0,
          right: 0,
          top: 0,
          child: Container(
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.black54, Colors.transparent],
              ),
            ),
            padding: const EdgeInsets.fromLTRB(12, 6, 4, 14),
            child: Row(
              children: [
                if (live)
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    margin: const EdgeInsets.only(right: 8),
                    decoration: BoxDecoration(
                      color: Colors.red,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                        S.tr('直播中 · 缓冲保护 {s} 秒',
                            {'s': '$liveBufferTargetSecs'}),
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 11,
                            fontWeight: FontWeight.bold)),
                  ),
                Expanded(
                  child: Text(
                    _selected?.name ?? '',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white, fontSize: 14),
                  ),
                ),
                if (_sleepRemainSec > 0)
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: Colors.black54,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      formatPlaybackTime(Duration(seconds: _sleepRemainSec)),
                      style: const TextStyle(color: Colors.white, fontSize: 11),
                    ),
                  ),
                IconButton(
                  tooltip: S.tr('睡眠定时'),
                  onPressed: _showSleepMenu,
                  icon: Icon(
                    _sleepRemainSec > 0 || _sleepAtEnd
                        ? Icons.bedtime
                        : Icons.bedtime_outlined,
                    color: Colors.white,
                    size: 22,
                  ),
                ),
                if (fullscreen)
                  IconButton(
                    tooltip: S.tr('截图'),
                    onPressed: _saveScreenshot,
                    icon: const Icon(Icons.photo_camera_outlined,
                        color: Colors.white, size: 22),
                  ),
              ],
            ),
          ),
        ),
        // 中央：上一频道 / 播放暂停 / 下一频道
        Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (multi)
                IconButton(
                  tooltip: S.tr('上一频道'),
                  onPressed: () => _switchChannel(-1),
                  icon: const Icon(Icons.skip_previous,
                      color: Colors.white, size: 36),
                ),
              IconButton(
                tooltip: _isPlaying ? S.tr('暂停') : S.tr('播放'),
                onPressed: _togglePlayPause,
                icon: Icon(
                  _isPlaying
                      ? Icons.pause_circle_filled
                      : Icons.play_circle_filled,
                  color: Colors.white,
                  size: 60,
                ),
              ),
              if (multi)
                IconButton(
                  tooltip: S.tr('下一频道'),
                  onPressed: () => _switchChannel(1),
                  icon: const Icon(Icons.skip_next,
                      color: Colors.white, size: 36),
                ),
            ],
          ),
        ),
        // 拖动目标时间气泡
        if (_dragValue != null && !live)
          Positioned(
            left: 0,
            right: 0,
            bottom: 56,
            child: Center(
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  formatPlaybackTime(_duration * _dragValue!),
                  style: const TextStyle(color: Colors.white, fontSize: 16),
                ),
              ),
            ),
          ),
        // 底栏：进度 / 时间 / 清晰度 / 设置 / 倍速 / 全屏
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: Container(
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.bottomCenter,
                end: Alignment.topCenter,
                colors: [Colors.black54, Colors.transparent],
              ),
            ),
            padding: const EdgeInsets.fromLTRB(12, 14, 4, 2),
            child: Row(
              children: [
                Text(
                  live
                      ? formatPlaybackTime(_position)
                      : '${formatPlaybackTime(_dragValue != null ? _duration * _dragValue! : (_position > _duration ? _duration : _position))} / ${formatPlaybackTime(_duration)}',
                  style: const TextStyle(color: Colors.white, fontSize: 12),
                ),
                Expanded(
                  child: live ? const SizedBox.shrink() : _buildSeekSlider(),
                ),
                if (_qualityOptions().isNotEmpty)
                  PopupMenuButton<int>(
                    tooltip: S.tr('清晰度'),
                    onSelected: (i) => _qualityOptions()[i].apply(),
                    itemBuilder: (_) => [
                      for (var i = 0; i < _qualityOptions().length; i++)
                        PopupMenuItem(
                            value: i, child: Text(_qualityOptions()[i].label)),
                    ],
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      child: Text(
                          _selected?.qualityLabel.isNotEmpty == true
                              ? _selected!.qualityLabel
                              : S.tr('清晰度'),
                          style: const TextStyle(
                              color: Colors.white, fontSize: 13)),
                    ),
                  ),
                PopupMenuButton<String>(
                  tooltip: S.tr('播放设置'),
                  onSelected: (v) {
                    if (v == 'hwdec') _toggleHwdec();
                    if (v == 'audio') _showTrackMenu(audio: true);
                    if (v == 'subtitle') _showTrackMenu(audio: false);
                  },
                  itemBuilder: (_) => [
                    PopupMenuItem(
                      value: 'hwdec',
                      child: Text(_hwdecOffUser
                          ? S.tr('解码：软解（点切换硬解）')
                          : S.tr('解码：硬解 {c}（点切换软解）', {
                              'c': _hwdecCurrent.isEmpty ||
                                      _hwdecCurrent == 'no'
                                  ? S.tr('自动')
                                  : _hwdecCurrent
                            })),
                    ),
                    PopupMenuItem(value: 'audio', child: Text(S.tr('音轨'))),
                    PopupMenuItem(
                        value: 'subtitle', child: Text(S.tr('字幕轨'))),
                  ],
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 4),
                    child: Icon(Icons.tune, color: Colors.white, size: 22),
                  ),
                ),
                PopupMenuButton<double>(
                  tooltip: S.tr('倍速'),
                  initialValue: _rate,
                  onSelected: _setRate,
                  itemBuilder: (_) => [
                    for (final r in [0.5, 1.0, 1.25, 1.5, 2.0])
                      PopupMenuItem(
                        value: r,
                        child: Text(r == 1.0 ? S.tr('正常速度') : '${r}x'),
                      ),
                  ],
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    child: Text('${_rate}x',
                        style:
                            const TextStyle(color: Colors.white, fontSize: 13)),
                  ),
                ),
                IconButton(
                  tooltip: fullscreen ? S.tr('退出全屏') : S.tr('全屏'),
                  onPressed: _toggleFullscreen,
                  icon: Icon(
                    fullscreen ? Icons.fullscreen_exit : Icons.fullscreen,
                    color: Colors.white,
                    size: 24,
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// 等分动作格的视觉部分：图标在上、短标签在下。标签单行省略、
  /// 永不竖排换行（旧版横排 icon+label 在小屏把「截图/录像/切片」
  /// 挤成竖排）。颜色全走 colorScheme，中性主题下自动适配；
  /// onDark 仅用于播放器画面上的结果条（画面区保持黑色）。
  Widget _actionTileVisual({
    required IconData icon,
    required String label,
    bool primary = false,
    bool onDark = false,
    bool enabled = true,
    Color? iconColor,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final fg = !enabled
        ? (onDark ? Colors.white38 : scheme.onSurfaceVariant)
        : primary
            ? scheme.onPrimary
            : onDark
                ? Colors.white
                : scheme.onSurface;
    return Container(
      height: 54,
      decoration: BoxDecoration(
        color: primary
            ? scheme.primary
            : onDark
                ? Colors.white.withValues(alpha: 0.10)
                : scheme.surfaceContainerLow,
        border: Border.all(
          color: primary
              ? scheme.primary
              : onDark
                  ? Colors.white24
                  : scheme.outlineVariant,
        ),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon,
              size: 20, color: enabled && iconColor != null ? iconColor : fg),
          const SizedBox(height: 3),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Text(
              label,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 11, height: 1.1, color: fg),
            ),
          ),
        ],
      ),
    );
  }

  /// 可点的等分动作格（见 [_actionTileVisual]）。
  Widget _buildActionTile({
    required IconData icon,
    required String label,
    required VoidCallback? onTap,
    bool primary = false,
    bool onDark = false,
    Color? iconColor,
  }) {
    return Semantics(
      button: true,
      enabled: onTap != null,
      label: label,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(12),
          child: ExcludeSemantics(
            child: _actionTileVisual(
              icon: icon,
              label: label,
              primary: primary,
              onDark: onDark,
              enabled: onTap != null,
              iconColor: iconColor,
            ),
          ),
        ),
      ),
    );
  }

  /// 捕获动作条（窗口下方常驻）：五等分图标+短标签——
  /// 截图 / 录像 / 切片 / OBS / 下载。OBS 点按开多选面板
  /// （交付 OBS 首行一键 + 官方平台推流在下，见
  /// _showObsSheet）；原「更多」只有转推、与首页推流重复，
  /// 已删整格。下载复用频道行的整文件下载（当前选中频道）。
  /// 定时录制入口暂时收起，服务器版再启用（引擎与已有任务照常
  /// 运行，见 _showScheduleDialog 上方注释）。
  Widget _buildCaptureBar() {
    if (_mediaState == _MediaState.result || !_playing) {
      return const SizedBox.shrink();
    }
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      child: Row(
        children: [
          Expanded(
            child: _buildActionTile(
              icon: Icons.photo_camera_outlined,
              label: S.tr('截图'),
              primary: true,
              onTap: _saveScreenshot,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: _buildActionTile(
              icon: _recording
                  ? Icons.stop_circle_outlined
                  : Icons.videocam_outlined,
              label: _recording ? S.tr('停止') : S.tr('录像'),
              iconColor: _recording ? scheme.error : null,
              onTap: _recording ? _stopRecording : _startRecording,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: _buildActionTile(
              icon: Icons.content_cut,
              label: S.tr('切片'),
              onTap: _clipping ? null : _clipLastMinute,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: _buildActionTile(
              icon: _obsRelay != null
                  ? Icons.cast_connected
                  : Icons.cast_outlined,
              label: _obsRelay != null ? S.tr('交付中') : 'OBS',
              primary: true,
              onTap: _obsBusy ? null : _showObsSheet,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: _buildActionTile(
              icon: Icons.download_outlined,
              label: S.tr('下载'),
              onTap: (_recording || _downloading || _selected == null)
                  ? null
                  : () => _downloadChannel(_selected!),
            ),
          ),
        ],
      ),
    );
  }

  /// 结果态控制条：全屏 / 分享 / 保存 / 剪辑或编辑 / 返回，
  /// 与捕获条同款五等分图标格（旧版横排按钮同样会竖排换行）。
  /// 浮在画面上，底色保持黑色半透明。
  Widget _buildResultBar() {
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: Container(
        color: Colors.black.withValues(alpha: 0.55),
        padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
        child: Row(
          children: [
            Expanded(
              child: _buildActionTile(
                icon: Icons.fullscreen,
                label: S.tr('全屏'),
                onDark: true,
                onTap: _fullscreenResult,
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: _buildActionTile(
                icon: Icons.share_outlined,
                label: S.tr('分享'),
                primary: true,
                onTap: () => ShareFlow.show(
                  context,
                  path: _resultPath!,
                  bytes: _previewBytes,
                  isVideo: _previewIsVideo,
                  source: S.tr('源流'),
                ),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: _buildActionTile(
                icon: Icons.save_alt_outlined,
                label: S.tr('保存'),
                onDark: true,
                onTap: () async {
                  final ok = await MediaSave.toAlbum(
                    path: _resultPath!,
                    bytes: _previewIsVideo ? null : _previewBytes,
                    isVideo: _previewIsVideo,
                  );
                  if (!mounted) return;
                  _toast(ok ? S.tr('已保存到相册「ScreenBridge」') : S.tr('保存失败，请重试'));
                },
              ),
            ),
            if (_previewIsVideo && VideoTrimmer.isSupported) ...[
              const SizedBox(width: 6),
              Expanded(
                child: _buildActionTile(
                  icon: Icons.content_cut,
                  label: S.tr('剪辑'),
                  onDark: true,
                  onTap: () async {
                    final trimmed =
                        await VideoTrimPage.show(context, _resultPath!, startSec: _position.inSeconds.toDouble());
                    if (trimmed == null || !mounted) return;
                    ShareFlow.show(
                      context,
                      path: trimmed.path,
                      bytes: trimmed.coverBytes ?? _previewBytes,
                      isVideo: true,
                      source: S.tr('源流'),
                    );
                  },
                ),
              ),
            ],
            if (!_previewIsVideo && _previewBytes != null) ...[
              const SizedBox(width: 6),
              Expanded(
                child: _buildActionTile(
                  icon: Icons.edit_outlined,
                  label: S.tr('编辑'),
                  onDark: true,
                  onTap: () async {
                    final edited =
                        await ImageEditorPage.show(context, _previewBytes!);
                    if (edited == null || !mounted) return;
                    ShareFlow.show(
                      context,
                      path: edited.path,
                      bytes: edited.bytes,
                      isVideo: false,
                      source: S.tr('源流'),
                    );
                  },
                ),
              ),
            ],
            const SizedBox(width: 6),
            Expanded(
              child: _buildActionTile(
                icon: Icons.play_arrow,
                label: S.tr('返回'),
                onDark: true,
                onTap: _backToPlayer,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 频道列表分页：每页 20 条，超一页才显示翻页条。
  /// fill=true（小屏/双栏右列）时列表 Expanded 独立滚动，
  /// 搜索行与翻页条固定，播放器与列表同屏；fill=false 时
  /// shrinkWrap 交给外层滚动（保留旧用法）。
  Widget _buildChannelPage({bool fill = false}) {
    // 过滤：搜索关键字 + 只看收藏
    final q = _searchCtrl.text.trim().toLowerCase();
    final filtered = _channels.where((c) {
      if (_showFavOnly && !ChannelFav.has(c)) return false;
      if (q.isEmpty) return true;
      return c.name.toLowerCase().contains(q) ||
          c.group.toLowerCase().contains(q);
    }).toList();

    final totalPages = (filtered.length / _pageSize).ceil();
    if (totalPages > 0 && _page >= totalPages) _page = totalPages - 1;
    final start = totalPages == 0 ? 0 : _page * _pageSize;
    final end = (start + _pageSize).clamp(0, filtered.length);
    final pageItems = filtered.sublist(start, end);
    final scheme = Theme.of(context).colorScheme;

    final Widget listBody;
    if (totalPages == 0) {
      final empty = Padding(
        padding: const EdgeInsets.all(24),
        child: Text(
          S.tr(_showFavOnly ? '还没有收藏的频道' : '没有匹配的频道'),
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodyMedium,
        ),
      );
      listBody = fill ? Center(child: empty) : empty;
    } else {
      listBody = ListView.separated(
        shrinkWrap: !fill,
        physics: fill ? null : const NeverScrollableScrollPhysics(),
        padding: const EdgeInsets.only(bottom: 8),
        itemCount: pageItems.length,
        separatorBuilder: (_, __) => const Divider(height: 1),
        itemBuilder: (_, i) {
          final c = pageItems[i];
          final active = _selected == c;
          final fav = ChannelFav.has(c);
          return ListTile(
            dense: true,
            visualDensity: VisualDensity.compact,
            contentPadding: const EdgeInsets.fromLTRB(12, 0, 4, 0),
            leading: Icon(
              active ? Icons.radio_button_checked : Icons.live_tv,
              size: 20,
              color: active ? scheme.primary : scheme.onSurfaceVariant,
            ),
            title: Text(
              c.name,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 14),
            ),
            subtitle: Text(
              (_health[c.url] == ChannelHealthStatus.dead
                      ? '${S.tr('已失效')} · '
                      : _health[c.url] == ChannelHealthStatus.slow
                          ? '${S.tr('较慢')} · '
                          : '') +
                  (c.isPending
                      ? '${S.tr('点选解析播放')}${c.durationSec > 0 ? ' · ${formatPlaybackTime(Duration(seconds: c.durationSec))}' : ''} · ${c.group}'
                      : c.group.isEmpty
                          ? S.tr('点一下播放，再用画面里的按钮控制')
                          : c.qualityLabel.isEmpty
                              ? c.group
                              : '${c.group} · ${c.qualityLabel}'),
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  icon: Icon(
                      MediaCache.isCached(cacheKeyFor(
                              sourceUrl: _currentSourceUrl,
                              name: c.name,
                              url: c.url))
                          ? Icons.offline_pin
                          : Icons.download_for_offline_outlined,
                      size: 20),
                  tooltip: S.tr('缓存离线看'),
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints.tightFor(width: 36, height: 36),
                  onPressed: (_recording || _downloading)
                      ? null
                      : () => _downloadChannel(c, toCache: true),
                ),
                IconButton(
                  icon: const Icon(Icons.download_outlined, size: 20),
                  tooltip: S.tr('下载文件'),
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints.tightFor(width: 36, height: 36),
                  onPressed: (_recording || _downloading)
                      ? null
                      : () => _downloadChannel(c),
                ),
                IconButton(
                  icon: Icon(fav ? Icons.star : Icons.star_border,
                      size: 20, color: fav ? scheme.primary : null),
                  tooltip: S.tr(fav ? '取消收藏' : '收藏频道'),
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints.tightFor(width: 36, height: 36),
                  onPressed: () async {
                    await ChannelFav.toggle(c);
                    if (mounted) setState(() {});
                  },
                ),
              ],
            ),
            onTap: _recording ? null : () => _selectChannel(c),
          );
        },
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 搜索 + 收藏过滤（无匹配时也保留，能改关键字/取消收藏过滤）
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 8, 2),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _searchCtrl,
                  decoration: InputDecoration(
                    hintText: S.tr('搜索频道'),
                    prefixIcon: const Icon(Icons.search, size: 18),
                    prefixIconConstraints:
                        const BoxConstraints(minWidth: 36, minHeight: 36),
                    isDense: true,
                    contentPadding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                  ),
                  onChanged: (_) => setState(() => _page = 0),
                ),
              ),
              IconButton(
                tooltip: S.tr('频道健康检查'),
                visualDensity: VisualDensity.compact,
                icon: _healthChecking
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.monitor_heart_outlined, size: 20),
                onPressed: _healthChecking ? null : _checkChannelHealth,
              ),
              IconButton(
                tooltip: S.tr('只看收藏'),
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  _showFavOnly ? Icons.star : Icons.star_border,
                  size: 20,
                  color: _showFavOnly ? scheme.primary : null,
                ),
                onPressed: () => setState(() {
                  _showFavOnly = !_showFavOnly;
                  _page = 0;
                }),
              ),
            ],
          ),
        ),
        if (fill) Expanded(child: listBody) else listBody,
        if (totalPages > 1)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 2, 12, 8),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                OutlinedButton.icon(
                  onPressed: _page > 0 ? () => setState(() => _page--) : null,
                  icon: const Icon(Icons.chevron_left, size: 18),
                  label: Text(S.tr('上一页'),
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  ),
                ),
                Text(
                  '${_page + 1} / $totalPages',
                  style: Theme.of(context).textTheme.labelLarge,
                ),
                OutlinedButton.icon(
                  onPressed: _page < totalPages - 1
                      ? () => setState(() => _page++)
                      : null,
                  icon: const Icon(Icons.chevron_right, size: 18),
                  label: Text(S.tr('下一页'),
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  /// 粘贴剪贴板到地址栏（只填入，不自动解析，行为与手贴一致）。
  Future<void> _pasteFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim();
    if (!mounted || text == null || text.isEmpty) return;
    setState(() => _urlCtrl.text = text);
  }

  /// 地址输入区：紧凑单行地址栏（输入 + 粘贴 + 解析）+
  /// 历史 chips 横滚行（可折叠）+ 状态/阶梯进度。
  /// compact（键盘弹出/矮屏）时收起历史与阶梯行，状态只留一行，
  /// 保证播放器与频道列表不被挤出屏幕。
  Widget _buildInputArea({bool compact = false}) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(_hPad, 8, _hPad, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 三合一：一个地址栏，自动识别来源（M3U / 平台直链 / 网盘直链）
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _urlCtrl,
                  focusNode: _urlFocus,
                  textInputAction: TextInputAction.go,
                  onSubmitted: (_) {
                    if (!_parsing) _parse();
                  },
                  decoration: InputDecoration(
                    hintText: S.tr('粘贴 M3U、m3u8、mp4 或网盘/平台直链'),
                    prefixIcon: const Icon(Icons.link, size: 18),
                    prefixIconConstraints:
                        const BoxConstraints(minWidth: 36, minHeight: 36),
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 11),
                    // 一键清空旧地址，方便直接粘贴新链接
                    suffixIcon: _urlCtrl.text.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(Icons.clear, size: 18),
                            tooltip: S.tr('清空地址'),
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints.tightFor(
                                width: 32, height: 32),
                            onPressed: () {
                              _urlCtrl.clear();
                              _urlFocus.requestFocus();
                              setState(() {});
                            },
                          ),
                    suffixIconConstraints:
                        const BoxConstraints(minWidth: 32, minHeight: 32),
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ),
              const SizedBox(width: 6),
              IconButton(
                tooltip: S.tr('粘贴'),
                onPressed: _pasteFromClipboard,
                icon: const Icon(Icons.content_paste_outlined, size: 20),
                style: IconButton.styleFrom(
                  backgroundColor: scheme.surfaceContainerLow,
                  foregroundColor: scheme.onSurfaceVariant,
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12)),
                  minimumSize: const Size(40, 40),
                  padding: EdgeInsets.zero,
                ),
              ),
              const SizedBox(width: 6),
              // 直播间地址获取辅助：各平台复制步骤 + 粘贴检测
              IconButton(
                tooltip: S.tr('如何获取直播间地址'),
                onPressed: () => showLiveRoomGuide(
                  context,
                  onUseUrl: (url) {
                    setState(() => _urlCtrl.text = url);
                    if (!_parsing) _parse();
                  },
                ),
                icon: const Icon(Icons.live_tv_outlined, size: 20),
                style: IconButton.styleFrom(
                  backgroundColor: scheme.surfaceContainerLow,
                  foregroundColor: scheme.onSurfaceVariant,
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12)),
                  minimumSize: const Size(40, 40),
                  padding: EdgeInsets.zero,
                ),
              ),
              const SizedBox(width: 6),
              // 地区预设：港台新闻直播群 + 日韩平台官方入口，
              // 只占一个图标，不占主 UI。
              IconButton(
                tooltip: S.tr('地区预设'),
                onPressed: () => showRegionalPresets(
                  context,
                  onUseUrl: (url) {
                    setState(() => _urlCtrl.text = url);
                    if (!_parsing) _parse();
                  },
                ),
                icon: const Icon(Icons.public_outlined, size: 20),
                style: IconButton.styleFrom(
                  backgroundColor: scheme.surfaceContainerLow,
                  foregroundColor: scheme.onSurfaceVariant,
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12)),
                  minimumSize: const Size(40, 40),
                  padding: EdgeInsets.zero,
                ),
              ),
              const SizedBox(width: 6),
              FilledButton(
                onPressed: _parsing ? null : _parse,
                style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 40),
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12)),
                ),
                child: _parsing
                    ? SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: scheme.onPrimary),
                      )
                    : Text(
                        S.tr('解析'),
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                      ),
              ),
            ],
          ),
          // 已有定时任务只提示、不给管理/新建入口：
          // 定时录制入口暂时收起，服务器版再启用（已有任务照常执行）。
          if (_schedules.any((e) => e.status == RecordScheduleStatus.pending))
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(
                children: [
                  Icon(Icons.alarm, size: 14, color: scheme.primary),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      () {
                        final next = _schedules.firstWhere(
                            (e) => e.status == RecordScheduleStatus.pending);
                        return S.tr('定时录制：{t} 录「{name}」', {
                          't': _fmtScheduleTime(next.startAt),
                          'name': next.channelName
                        });
                      }(),
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                ],
              ),
            ),
          if (_status.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              // 默认最多 3 行保同屏；点一下展开，失败诊断不丢尾巴
              child: GestureDetector(
                onTap: compact
                    ? null
                    : () => setState(() => _statusExpanded = !_statusExpanded),
                child: Text(
                  _status,
                  maxLines: compact ? 1 : (_statusExpanded ? null : 3),
                  overflow: _statusExpanded && !compact
                      ? TextOverflow.visible
                      : TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ),
          if (_status.isNotEmpty && !_diag.isEmpty)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                icon: const Icon(Icons.copy_all_outlined, size: 14),
                label: Text(S.tr('复制诊断日志')),
                onPressed: () async {
                  // player 行在 open 时已记（player-open），
                  // 复制时不再追加，重复复制不堆重复行。
                  final proxyStats =
                      BoundedRangeProxy.instance.diagnosticsSnapshot();
                  await Clipboard.setData(ClipboardData(
                      text: _diag.format(
                            platform: Platform.operatingSystem,
                            sourceUrl: extractFirstUrl(_urlCtrl.text),
                            status: _status,
                          ) +
                          (proxyStats.isEmpty
                              ? ''
                              : '\n${proxyStats.join('\n')}')));
                  _toast(S.tr('诊断日志已复制（不含 Cookie/签名）'));
                },
              ),
            ),
          if (_stallStatus.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.sync_problem, size: 14, color: scheme.error),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _stallStatus,
                      style: Theme.of(context)
                          .textTheme
                          .bodySmall
                          ?.copyWith(color: scheme.error),
                    ),
                  ),
                ],
              ),
            ),
          if (!compact && _stage != PlaybackStage.idle) _buildStageGuide(),
          if (!compact && _stats != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                S.tr('{seg} 段 · {kb} KB', {
                      'seg': '${_stats!.segments}',
                      'kb': (_stats!.bytes / 1024).toStringAsFixed(0),
                    }) +
                    (_stats!.failedSegments > 0
                        ? ' · ${S.tr('已跳过 {n} 个失败分段', {
                                'n': '${_stats!.failedSegments}'
                              })}'
                        : ''),
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelSmall,
              ),
            ),
        ],
      ),
    );
  }

  /// 频道区：最近播放 chips 行（紧凑单行）+ 空状态或频道列表。
  /// fill=true 时列表占满剩余高度独立滚动（小屏同屏布局）。
  Widget _buildChannelSection({bool fill = false, bool compact = false}) {
    final Widget body;
    if (_channels.isEmpty) {
      final empty = Padding(
        padding: const EdgeInsets.all(24),
        child: Text(
          S.tr('填入地址并点「解析频道」，\n频道会显示在这里。'),
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodyMedium,
        ),
      );
      body = fill ? Center(child: empty) : empty;
    } else {
      body = _buildChannelPage(fill: fill);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!compact && MediaCache.items.isNotEmpty) _buildCacheRow(),
        if (fill) Expanded(child: body) else body,
      ],
    );
  }

  /// 离线缓存：点条目直接播本地文件（断网可用），× 删除缓存。
  Widget _buildCacheRow() {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 8, 0),
      child: SizedBox(
        height: 32,
        child: Row(
          children: [
            Tooltip(
              message: S.tr('离线缓存'),
              child: Icon(Icons.offline_pin,
                  size: 16, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(width: 4),
            Text('${MediaCache.items.length}',
                style: Theme.of(context).textTheme.labelSmall),
            const SizedBox(width: 6),
            Expanded(
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: MediaCache.items.length,
                separatorBuilder: (_, __) => const SizedBox(width: 6),
                itemBuilder: (_, i) {
                  final e = MediaCache.items[i];
                  Future<void> remove() async {
                    await MediaCache.remove(e.key);
                    if (mounted) setState(() {});
                  }

                  return InkWell(
                    onTap: () async {
                      final path = await MediaCache.localPathFor(e.key);
                      if (path == null) {
                        _toast(S.tr('缓存文件不在了，已从列表移除'));
                        await remove();
                        return;
                      }
                      _recentGen++;
                      await _selectChannel(StreamChannel(
                          name: e.name,
                          url: path,
                          group: S.tr('离线缓存')));
                    },
                    onLongPress: remove,
                    onSecondaryTap: remove,
                    child: Chip(
                      avatar: const Icon(Icons.offline_pin, size: 14),
                      label: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 110),
                        child: Text(e.name,
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.labelSmall),
                      ),
                      deleteIcon: const Icon(Icons.close, size: 14),
                      deleteIconColor: scheme.onSurfaceVariant,
                      onDeleted: remove,
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize:
                          MaterialTapTargetSize.shrinkWrap,
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 全屏播放：整页只剩画面（同一 Video 控件，不推新路由）。
    // 返回键先退全屏，不退页面。
    if (_fullscreen) {
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _toggleFullscreen();
        },
        child: Scaffold(
          backgroundColor: Colors.black,
          body: _buildMediaWindow(fullscreen: true),
        ),
      );
    }
    // 大屏（平板横屏/桌面宽窗）双栏：左播放+捕获，右频道列表
    // 独立滚动；小屏单列同屏：地址栏+播放器+动作条固定，
    // 频道列表 Expanded 独立滚动，不再被整页滚动推到折叠线下。
    final wide = MediaQuery.sizeOf(context).width >= 900;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          S.tr('源流播放 · 截图 / 录像'),
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          IconButton(
            tooltip: S.tr('怎么拿地址'),
            onPressed: _showHelp,
            icon: const Icon(Icons.help_outline),
          ),
        ],
      ),
      body: wide
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  flex: 3,
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _buildInputArea(),
                        _buildMediaWindow(),
                        _buildCaptureBar(),
                        _buildObsStatusBar(),
                        const SizedBox(height: 24),
                      ],
                    ),
                  ),
                ),
                const VerticalDivider(width: 1),
                Expanded(
                  flex: 2,
                  child: _buildChannelSection(fill: true),
                ),
              ],
            )
          : LayoutBuilder(
              builder: (context, constraints) {
                // 矮屏（键盘弹出/横屏小高）：收起历史/阶梯/最近播放，
                // 播放器限高，列表始终留有可见高度、不溢出。
                final compact = constraints.maxHeight < 560;
                final playerCap = (constraints.maxHeight * 0.38)
                    .clamp(96.0, 420.0)
                    .toDouble();
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _buildInputArea(compact: compact),
                    _buildMediaWindow(maxHeight: playerCap),
                    _buildCaptureBar(),
                    _buildObsStatusBar(),
                    Expanded(
                      child: _buildChannelSection(fill: true, compact: compact),
                    ),
                  ],
                );
              },
            ),
    );
  }
}
