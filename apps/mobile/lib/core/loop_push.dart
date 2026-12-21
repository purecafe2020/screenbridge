import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'app_data.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'bgm_track.dart';
import 'ffmpeg_loop.dart';
import 'flv_muxer.dart';
import 'hls_playlist.dart';
import 'hls_recorder.dart' show StreamSourceException;
import 'license.dart';
import 'live_clip.dart' show SeparateAudioTrack, fetchHlsSegmentBytes;
import 'live_push.dart' show RelayConsent, relayGate, RelayGate;
import 'l10n.dart';
import 'mp4_demuxer.dart';
import 'rtmp.dart';
import 'smart_fill.dart';
import 'ts_demuxer.dart';
import 'ts_muxer.dart' show tsHasAudioStream, tsHasVideoStream;

/// 无人推流直播（播单循环推流）：用户自建播单，App 按序把播单
/// 内容推到用户自己的 RTMP 地址，播完自动下一条，可循环，无人
/// 值守。注册版功能，与转推同一合规闸门（只推自己有权分发的
/// 内容、来源与目标都是用户自己的、无内置内容、不落盘保存
/// 推流内容，仅播单元数据持久化，推流码永不落盘）。
///
/// 诚实限制：条目切换不是帧级无缝（会有短暂间隔/黑屏，时间戳
/// 保持单调）；电视画面是直播源，不进播单；本地文件只支持
/// H.264+AAC 的 MP4/MOV remux，其他编码如实跳过并记日志；
/// 直播 HLS 条目没有结束点，会一直推到出错或手动停止。

enum LoopItemKind { localFile, hlsUrl }

/// 包装槽位：片头（每轮或仅开播时播）/ 片尾（每轮末尾播）。
enum LoopItemSlot { none, intro, outro }

class LoopItem {
  LoopItem({
    required this.id,
    required this.kind,
    required this.title,
    required this.source,
    this.headers = const {},
    this.enabled = true,
    this.status = '',
    this.slot = LoopItemSlot.none,
  });

  final String id;
  final LoopItemKind kind;
  String title;

  /// localFile = 文件路径；hlsUrl = HLS 地址。
  final String source;
  final Map<String, String> headers;
  bool enabled;
  LoopItemSlot slot;

  /// 最近一次播放状态（运行时，不持久化）：如「已播完」「跳过：…」。
  String status;

  Map<String, dynamic> toJson() => {
        'id': id,
        'kind': kind.name,
        'title': title,
        'source': source,
        if (headers.isNotEmpty) 'headers': headers,
        'enabled': enabled,
        if (slot != LoopItemSlot.none) 'slot': slot.name,
      };

  factory LoopItem.fromJson(Map<String, dynamic> j) => LoopItem(
        id: j['id'] as String? ?? '',
        kind: (j['kind'] as String?) == 'hlsUrl'
            ? LoopItemKind.hlsUrl
            : LoopItemKind.localFile,
        title: j['title'] as String? ?? '',
        source: j['source'] as String? ?? '',
        headers: ((j['headers'] as Map?) ?? const {})
            .map((k, v) => MapEntry('$k', '$v')),
        enabled: j['enabled'] as bool? ?? true,
        slot: switch (j['slot'] as String?) {
          'intro' => LoopItemSlot.intro,
          'outro' => LoopItemSlot.outro,
          _ => LoopItemSlot.none,
        },
      );
}

/// 播单持久化（仅元数据：标题/路径或地址/启用状态；无推流码）。
class LoopPlaylistStore {
  LoopPlaylistStore._();

  static const String _file = '.sb_loop_playlist.json';

  static Future<File> _f() async {
    final dir = await AppData.documents();
    return File('${dir.path}${Platform.pathSeparator}$_file');
  }

  static Future<({List<LoopItem> items, bool loop})> load() async {
    try {
      final f = await _f();
      if (!f.existsSync()) return (items: <LoopItem>[], loop: true);
      final j = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
      final items = ((j['items'] as List?) ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(LoopItem.fromJson)
          .where((i) => i.source.isNotEmpty)
          .toList();
      return (items: items, loop: j['loop'] as bool? ?? true);
    } catch (_) {
      return (items: <LoopItem>[], loop: true);
    }
  }

  static Future<void> save(List<LoopItem> items, bool loop) async {
    try {
      await (await _f()).writeAsString(jsonEncode({
        'loop': loop,
        'items': items.map((i) => i.toJson()).toList(),
      }));
    } catch (_) {}
  }
}

/// 推流通道配置持久化（预设+名称+服务器地址；推流码永不落盘）。
class PushTargetsStore {
  PushTargetsStore._();
  static const String _file = '.sb_push_targets.json';

  static Future<List<Map<String, String>>> load() async {
    try {
      final dir = await AppData.documents();
      final f = File('${dir.path}${Platform.pathSeparator}$_file');
      if (!f.existsSync()) return const [];
      final list = jsonDecode(f.readAsStringSync()) as List<dynamic>;
      return list
          .whereType<Map<String, dynamic>>()
          .map((j) => j.map((k, v) => MapEntry(k, '$v')))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  static Future<void> save(List<Map<String, String>> targets) async {
    try {
      final dir = await AppData.documents();
      await File('${dir.path}${Platform.pathSeparator}$_file')
          .writeAsString(jsonEncode(targets));
    } catch (_) {}
  }
}

/// 推流连接断开（区别于条目源错误：断开走重连，源错误走跳过）。
class LoopConnectionException implements Exception {
  LoopConnectionException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 平台预设（仅填服务器地址模板 + 引导，推流码永远用户自填）。
/// 抖音/快手/视频号不提供假一键：这些平台第三方 RTMP 推流需
/// 平台直播权限/白名单，只能按自定义地址填平台给的地址。
class PushPreset {
  const PushPreset(this.id, this.name, this.server, this.guidance);
  final String id;
  final String name;
  final String server;
  final String guidance;
}

const List<PushPreset> pushPresets = [
  PushPreset('bilibili', '哔哩哔哩', 'rtmp://live-push.bilivideo.com/live-bvc/',
      '在 B 站直播中心开播后复制推流地址与推流码（地址可能因账号而异，以后台为准）'),
  PushPreset('youtube', 'YouTube', 'rtmp://a.rtmp.youtube.com/live2',
      '在 YouTube 直播控制室复制串流网址与串流密钥'),
  PushPreset('twitch', 'Twitch', 'rtmp://live.twitch.tv/app/',
      '在 Twitch 创作者仪表板复制主串流密钥'),
  PushPreset('douyin', '抖音（需平台权限）', '',
      '抖音第三方 RTMP 推流需平台直播权限/白名单；有权限时把平台给的推流地址填到服务器地址里'),
  PushPreset('kuaishou', '快手（需平台权限）', '',
      '快手第三方 RTMP 推流需平台直播权限/白名单；有权限时把平台给的推流地址填到服务器地址里'),
  PushPreset('channels', '微信视频号（需平台权限）', '',
      '视频号第三方 RTMP 推流需平台直播权限/白名单；有权限时把平台给的推流地址填到服务器地址里'),
  PushPreset('custom', '自定义地址', '', '填你自己直播间/服务器的 RTMP 地址'),
];

/// 一个推流目标通道（多通道 fan-out 的一路）。
class FanoutChannel {
  FanoutChannel({
    required this.name,
    required this.sendVideo,
    required this.sendAudio,
    this.reconnect,
    this.onChanged,
    this.delay = _realDelay,
  });

  final String name;
  final void Function(int tsMs, Uint8List payload) sendVideo;
  final void Function(int tsMs, Uint8List payload) sendAudio;

  /// 重连动作（重建该路 RTMP 连接）；成功返回后通道恢复 live。
  final Future<void> Function()? reconnect;
  final void Function()? onChanged;
  final Future<void> Function(Duration d) delay;
  static Future<void> _realDelay(Duration d) => Future<void>.delayed(d);

  bool live = true;
  String status = '';
  int reconnectAttempt = 0;
  bool _reconnecting = false;
  bool _stopped = false;

  /// 尝试发送；失败标记 down 并后台退避重连，不抛给其他通道。
  bool trySendVideo(int ts, Uint8List payload) =>
      _try(() => sendVideo(ts, payload));
  bool trySendAudio(int ts, Uint8List payload) =>
      _try(() => sendAudio(ts, payload));

  bool _try(void Function() send) {
    if (!live) return false;
    try {
      send();
      return true;
    } catch (e) {
      live = false;
      status = '$e';
      onChanged?.call();
      _scheduleReconnect();
      return false;
    }
  }

  void _scheduleReconnect() {
    if (_reconnecting || _stopped || reconnect == null) return;
    _reconnecting = true;
    unawaited(() async {
      while (!_stopped && !live) {
        await delay(reconnectBackoff(reconnectAttempt++));
        if (_stopped) break;
        try {
          await reconnect!();
          live = true;
          status = '';
          reconnectAttempt = 0;
        } catch (e) {
          status = '$e';
        }
        onChanged?.call();
      }
      _reconnecting = false;
    }());
  }

  /// 引擎全断线时同步重连一次（返回是否恢复）。
  Future<bool> reconnectNow() async {
    if (live) return true;
    if (reconnect == null) return false;
    try {
      await reconnect!();
      live = true;
      status = '';
      reconnectAttempt = 0;
      onChanged?.call();
      return true;
    } catch (e) {
      status = '$e';
      onChanged?.call();
      return false;
    }
  }

  void stop() {
    _stopped = true;
    live = false;
  }

  /// 初始连接失败：标记 down 并启动后台退避重连。
  void markDown(String status) {
    live = false;
    this.status = status;
    _scheduleReconnect();
  }
}

/// 多目标 fan-out：同一 FLV 流同时发往多个 RTMP 目标，
/// 单路失败不影响其他路；全部断开才抛 LoopConnectionException
/// 交引擎退避重连。
class PushFanout {
  PushFanout(this.channels);
  final List<FanoutChannel> channels;

  bool get anyLive => channels.any((c) => c.live);

  void emitVideo(int ts, Uint8List payload) {
    var sent = false;
    for (final c in channels) {
      if (c.trySendVideo(ts, payload)) sent = true;
    }
    if (!sent && channels.isNotEmpty) {
      throw LoopConnectionException(S.tr('全部推流通道已断开'));
    }
  }

  void emitAudio(int ts, Uint8List payload) {
    var sent = false;
    for (final c in channels) {
      if (c.trySendAudio(ts, payload)) sent = true;
    }
    if (!sent && channels.isNotEmpty) {
      throw LoopConnectionException(S.tr('全部推流通道已断开'));
    }
  }
}

/// 条目播放时往外发帧的出口：把条目内时间戳映射到会话单调
/// 时间轴（切换条目时引擎推进 base，RTMP 时间戳永不回退）。
class LoopPushSink {
  LoopPushSink({required this.sendVideo, required this.sendAudio});

  final void Function(int tsMs, Uint8List payload) sendVideo;
  final void Function(int tsMs, Uint8List payload) sendAudio;

  int _baseTs = 0;
  int _lastTs = 0;
  int get lastTs => _lastTs;

  /// 最近的 AVC/AAC sequence header（多通道中途重连时补发）。
  Uint8List? lastVideoSeqHeader;
  Uint8List? lastAudioSeqHeader;

  /// 新条目开始：base 推进到上一条末尾 + 小间隔。
  void beginItem() {
    _baseTs = _lastTs == 0 ? 0 : _lastTs + 100;
  }

  void emitVideo(int itemTsMs, Uint8List payload) {
    if (payload.length > 1 && payload[1] == 0x00) {
      lastVideoSeqHeader = payload;
    }
    final ts = _baseTs + (itemTsMs < 0 ? 0 : itemTsMs);
    if (ts > _lastTs) _lastTs = ts;
    try {
      sendVideo(ts, payload);
    } on RtmpTargetException catch (e) {
      throw LoopConnectionException(e.message);
    }
  }

  void emitAudio(int itemTsMs, Uint8List payload) {
    if (payload.length > 1 && payload[1] == 0x00) {
      lastAudioSeqHeader = payload;
    }
    final ts = _baseTs + (itemTsMs < 0 ? 0 : itemTsMs);
    if (ts > _lastTs) _lastTs = ts;
    try {
      sendAudio(ts, payload);
    } on RtmpTargetException catch (e) {
      throw LoopConnectionException(e.message);
    }
  }
}

typedef LoopItemPlayer = Future<void> Function(
    LoopItem item, LoopPushSink sink, bool Function() isCancelled);

/// 重连退避（纯函数）：2,4,8,16,30,30… 秒。
Duration reconnectBackoff(int attempt) {
  final sec = attempt >= 5 ? 30 : (1 << (attempt + 1));
  return Duration(seconds: sec > 30 ? 30 : sec);
}

/// 播单引擎状态机：按序播放、出错跳过、循环/单次、断线重连
/// 后重播当前条目。条目播放与重连动作注入，便于单测。
class LoopPushEngine {
  LoopPushEngine({
    required this.items,
    required this.loop,
    this.introEachLoop = false,
    required this.playItem,
    required this.sink,
    this.reconnect,
    this.onLog,
    this.onChanged,
    this.delay = _realDelay,
  });

  final List<LoopItem> items;
  final bool loop;

  /// 片头每轮都播（true）还是仅开播第一轮播（false）。
  final bool introEachLoop;
  final LoopItemPlayer playItem;
  final LoopPushSink sink;

  /// 断线重连动作（重建 RTMP 连接）；null 表示不重连、直接停。
  final Future<void> Function()? reconnect;
  final void Function(String line)? onLog;
  final void Function()? onChanged;
  final Future<void> Function(Duration d) delay;

  static Future<void> _realDelay(Duration d) => Future<void>.delayed(d);

  bool _stopped = false;
  bool running = false;
  int currentIndex = -1;
  int loopCount = 0;
  DateTime? itemStartedAt;
  final List<String> log = [];

  LoopItem? get currentItem =>
      currentIndex >= 0 && currentIndex < items.length
          ? items[currentIndex]
          : null;

  Duration get itemElapsed => itemStartedAt == null
      ? Duration.zero
      : DateTime.now().difference(itemStartedAt!);

  /// 外部（条目播放器）往引擎日志里记一行，如配乐/填充的
  /// 如实提示；与内部日志同一通道，播单页可见。
  void logLine(String line) => _log(line);

  void _log(String line) {
    log.add(line);
    if (log.length > 100) log.removeAt(0);
    onLog?.call(line);
    onChanged?.call();
  }

  void stop() {
    _stopped = true;
  }

  /// 一轮的播放顺序（纯函数）：片头（首轮或每轮）→ 普通条目
  /// → 片尾。全部禁用时返回空。
  static List<LoopItem> orderForRound(
    List<LoopItem> items, {
    required int round,
    required bool introEachLoop,
  }) {
    final enabled = items.where((i) => i.enabled).toList();
    final intro = enabled.where((i) => i.slot == LoopItemSlot.intro);
    final outro = enabled.where((i) => i.slot == LoopItemSlot.outro);
    final normal = enabled.where((i) => i.slot == LoopItemSlot.none);
    return [
      if (round == 0 || introEachLoop) ...intro,
      ...normal,
      ...outro,
    ];
  }

  Future<void> run() async {
    final enabled = items.where((i) => i.enabled).toList();
    if (enabled.isEmpty) {
      _log(S.tr('播单里没有启用的条目'));
      return;
    }
    running = true;
    onChanged?.call();
    var reconnectAttempt = 0;
    try {
      var round = 0;
      while (!_stopped) {
        var playedAny = false;
        for (final item in orderForRound(items,
            round: round, introEachLoop: introEachLoop)) {
          if (_stopped) break;
          currentIndex = items.indexOf(item);
          itemStartedAt = DateTime.now();
          item.status = S.tr('推流中');
          sink.beginItem();
          _log(S.tr('开始推流「{t}」', {'t': item.title}));
          onChanged?.call();
          try {
            await playItem(item, sink, () => _stopped);
            reconnectAttempt = 0;
            playedAny = true;
            if (!_stopped) {
              item.status = S.tr('已播完');
              _log(S.tr('「{t}」播完', {'t': item.title}));
            }
          } on LoopConnectionException catch (e) {
            if (_stopped) break;
            item.status = S.tr('连接断开');
            _log(S.tr('推流连接断开：{e}', {'e': e.message}));
            if (reconnect == null) {
              _stopped = true;
              break;
            }
            // 退避重连，成功后重播当前条目（从头播，直播间
            // 会看到短暂中断，如实记日志）。
            var reconnected = false;
            while (!_stopped && !reconnected) {
              final wait = reconnectBackoff(reconnectAttempt++);
              _log(S.tr('{s} 秒后重连…', {'s': '${wait.inSeconds}'}));
              await delay(wait);
              if (_stopped) break;
              try {
                await reconnect!();
                reconnected = true;
                reconnectAttempt = 0;
                _log(S.tr('重连成功，重新推流「{t}」', {'t': item.title}));
              } catch (err) {
                _log(S.tr('重连失败：{e}', {'e': '$err'}));
              }
            }
            if (_stopped) break;
            // 重播当前条目：把 for 循环的当前项再跑一遍
            playedAny = true;
            sink.beginItem();
            itemStartedAt = DateTime.now();
            try {
              await playItem(item, sink, () => _stopped);
              if (!_stopped) item.status = S.tr('已播完');
            } catch (err) {
              if (!_stopped) {
                item.status = S.tr('跳过：{e}', {'e': '$err'});
                _log(S.tr('「{t}」出错跳过：{e}', {'t': item.title, 'e': '$err'}));
              }
            }
          } catch (e) {
            if (_stopped) break;
            item.status = S.tr('跳过：{e}', {'e': '$e'});
            _log(S.tr('「{t}」出错跳过：{e}', {'t': item.title, 'e': '$e'}));
          }
          onChanged?.call();
        }
        if (_stopped) break;
        if (!loop) break;
        round++;
        loopCount++;
        _log(S.tr('播单第 {n} 轮播完，开始下一轮', {'n': '$loopCount'}));
        if (!playedAny) {
          // 整轮全失败：退避一会再试，避免无人值守时疯狂空转
          await delay(reconnectBackoff(reconnectAttempt++));
        }
      }
    } finally {
      running = false;
      currentIndex = -1;
      itemStartedAt = null;
      onChanged?.call();
    }
  }
}

/// 一个推流目标配置（名称 + 已解析的 RTMP 目标；推流码在
/// RtmpTarget 里，仅内存）。
class LoopTargetConfig {
  const LoopTargetConfig({required this.name, required this.target});
  final String name;
  final RtmpTarget target;
}

/// 一次无人推流会话：多目标 RTMP fan-out + 播单引擎 + 保活。
class LoopPushSession {
  LoopPushSession._(this.targets, this.engine, this.channels);

  final List<LoopTargetConfig> targets;
  final LoopPushEngine engine;
  final List<FanoutChannel> channels;
  final PushStateMachine state = PushStateMachine();
  final Map<FanoutChannel, RtmpPublisher> _publishers = {};
  DateTime? _liveSince;

  static LoopPushSession? _active;
  static LoopPushSession? get active => _active;
  static bool get hasActive => _active != null && _active!.state.isActive;

  Duration get liveDuration =>
      _liveSince == null ? Duration.zero : DateTime.now().difference(_liveSince!);

  /// 兼容单目标显示（首个目标）。
  RtmpTarget get target => targets.first.target;

  static Future<LoopPushSession> start(
    List<LoopTargetConfig> targets, {
    required List<LoopItem> items,
    required bool loop,
    bool introEachLoop = false,
    SmartFillMode smartFillMode = SmartFillMode.off,
    String bgmPath = '',
    String watermarkPath = '',
    void Function()? onChanged,
  }) async {
    if (hasActive || PushActivity.busy) {
      throw StreamSourceException(S.tr('已有一路推流在进行，先停止当前推流'));
    }
    final gate =
        relayGate(isPro: License.isPro, consented: RelayConsent.consented);
    if (gate != RelayGate.ok) {
      throw StreamSourceException(gate == RelayGate.needsPro
          ? S.tr('无人推流直播是注册版功能')
          : S.tr('请先确认转推合规声明'));
    }
    if (targets.isEmpty) {
      throw StreamSourceException(S.tr('至少添加一个推流通道'));
    }
    if (items.where((i) => i.enabled).isEmpty) {
      throw StreamSourceException(S.tr('播单里没有启用的条目'));
    }
    late final LoopPushSession session;
    final channels = <FanoutChannel>[];
    for (final cfg in targets) {
      late final FanoutChannel channel;
      channel = FanoutChannel(
        name: cfg.name,
        sendVideo: (ts, payload) {
          final pub = session._publishers[channel];
          if (pub == null || pub.isClosed) {
            throw RtmpTargetException(S.tr('推流连接已断开'));
          }
          pub.sendVideo(ts, payload);
        },
        sendAudio: (ts, payload) {
          final pub = session._publishers[channel];
          if (pub == null || pub.isClosed) {
            throw RtmpTargetException(S.tr('推流连接已断开'));
          }
          pub.sendAudio(ts, payload);
        },
        reconnect: () async {
          await session._publishers[channel]?.close();
          final pub = RtmpPublisher(cfg.target);
          session._publishers[channel] = pub;
          await pub.connectAndPublish();
          // 中途重连的通道要补发 sequence header 才能解码
          session._replaySeqHeaders(channel);
        },
        onChanged: onChanged,
      );
      channels.add(channel);
    }
    // 配乐/配音先加载校验：文件坏/格式不支持在开播前如实
    // 报错，不等推到无声条目才发现没声音。
    BgmTrack? bgm;
    if (bgmPath.isNotEmpty) {
      try {
        bgm = await loadBgmTrack(bgmPath);
      } on BgmUnsupported catch (e) {
        throw StreamSourceException(e.reason);
      }
    }
    final fanout = PushFanout(channels);
    final sink = LoopPushSink(
      sendVideo: fanout.emitVideo,
      sendAudio: fanout.emitAudio,
    );
    late final LoopPushEngine engine;
    engine = LoopPushEngine(
      items: items,
      loop: loop,
      introEachLoop: introEachLoop,
      sink: sink,
      playItem: (item, sink, isCancelled) => playLoopItem(
        item,
        sink,
        isCancelled,
        smartFillMode: smartFillMode,
        bgm: bgm,
        watermarkPath: watermarkPath,
        onLog: engine.logLine,
      ),
      reconnect: () async {
        var any = false;
        for (final c in channels) {
          if (await c.reconnectNow()) any = true;
        }
        if (!any) throw Exception(S.tr('全部推流通道重连失败'));
      },
      onChanged: onChanged,
    );
    session = LoopPushSession._(targets, engine, channels);
    // 缓存 sequence header 供中途重连通道补发
    session._sink = sink;
    _active = session;
    PushActivity.claim(session);
    session.state.beginConnect();
    onChanged?.call();
    try {
      var connected = 0;
      Object? lastError;
      for (var i = 0; i < targets.length; i++) {
        try {
          final pub = RtmpPublisher(targets[i].target);
          session._publishers[channels[i]] = pub;
          await pub.connectAndPublish();
          channels[i].live = true;
          channels[i].status = '';
          connected++;
        } catch (e) {
          lastError = e;
          channels[i].live = false;
          channels[i].status = e is RtmpTargetException ? e.message : '$e';
          // 该路后台退避重连，不拖垮其他路
          channels[i].markDown(channels[i].status);
        }
        onChanged?.call();
      }
      if (connected == 0) {
        throw lastError ?? Exception(S.tr('全部推流通道连接失败'));
      }
      session.state.markLive();
      session._liveSince = DateTime.now();
      try {
        await WakelockPlus.enable();
      } catch (_) {}
      onChanged?.call();
      unawaited(session._runEngine(onChanged));
      return session;
    } catch (e) {
      session.state.markError(e is RtmpTargetException ? e.message : '$e');
      for (final c in channels) {
        c.stop();
      }
      for (final pub in session._publishers.values) {
        await pub.close();
      }
      if (identical(_active, session)) _active = null;
      PushActivity.release(session);
      onChanged?.call();
      rethrow;
    }
  }

  LoopPushSink? _sink;

  void _replaySeqHeaders(FanoutChannel channel) {
    final sink = _sink;
    if (sink == null) return;
    final v = sink.lastVideoSeqHeader;
    if (v != null) channel.trySendVideo(sink.lastTs, v);
    final a = sink.lastAudioSeqHeader;
    if (a != null) channel.trySendAudio(sink.lastTs, a);
  }

  Future<void> _runEngine(void Function()? onChanged) async {
    await engine.run();
    if (state.phase == PushPhase.live) {
      await stop();
    }
    onChanged?.call();
  }

  Future<void> stop() async {
    if (state.phase == PushPhase.idle) return;
    state.beginStop();
    engine.stop();
    for (final c in channels) {
      c.stop();
    }
    for (final pub in _publishers.values) {
      await pub.close();
    }
    _publishers.clear();
    try {
      await WakelockPlus.disable();
    } catch (_) {}
    if (state.phase != PushPhase.error) state.markStopped();
    if (identical(_active, this)) _active = null;
    PushActivity.release(this);
  }
}

/// 条目播放分发：本地 MP4/MOV remux / HLS 源（点播播完结束，
/// 直播一直推到出错或停止）。
Future<void> playLoopItem(
  LoopItem item,
  LoopPushSink sink,
  bool Function() isCancelled, {
  SmartFillMode smartFillMode = SmartFillMode.off,
  BgmTrack? bgm,
  String watermarkPath = '',
  void Function(String line)? onLog,
}) async {
  switch (item.kind) {
    case LoopItemKind.localFile:
      await _playLocalFile(item, sink, isCancelled,
          smartFillMode: smartFillMode,
          bgm: bgm,
          watermarkPath: watermarkPath,
          onLog: onLog);
    case LoopItemKind.hlsUrl:
      await _playHls(item, sink, isCancelled,
          smartFillMode: smartFillMode, bgm: bgm, onLog: onLog);
  }
}

/// 智能填充视频决策提示：remux 管线无法逐帧合成填充画面，
/// 探测到源比例与 16:9 不同且填充开启时如实记日志，
/// 推流仍为原画面（不拉伸、不假装已填充）。
void _logSmartFillDecision(
  int width,
  int height,
  SmartFillMode mode,
  void Function(String line)? onLog,
) {
  if (mode == SmartFillMode.off || onLog == null) return;
  final layout =
      planSmartFill(srcWidth: width, srcHeight: height, mode: mode);
  if (!layout.needsFill) return;
  onLog(S.tr(
      '智能填充：源 {w}x{h} 与 16:9 比例不同，视频合成需要转码管线，'
      '当前推流为原画面（封面图填充已生效）',
      {'w': '$width', 'h': '$height'}));
}

/// 按条目时间戳节流：不早于「条目开始 + ts - 1.5s 提前量」发送。
class _Throttler {
  _Throttler() : _startedAt = DateTime.now();
  final DateTime _startedAt;
  Future<void> waitFor(int tsMs) async {
    final due = tsMs - 1500;
    final elapsed = DateTime.now().difference(_startedAt).inMilliseconds;
    if (due > elapsed) {
      await Future<void>.delayed(Duration(milliseconds: due - elapsed));
    }
  }
}

Future<void> _playLocalFile(
  LoopItem item,
  LoopPushSink sink,
  bool Function() isCancelled, {
  SmartFillMode smartFillMode = SmartFillMode.off,
  BgmTrack? bgm,
  String watermarkPath = '',
  void Function(String line)? onLog,
}) async {
  final file = File(item.source);
  if (!await file.exists()) {
    throw StreamSourceException(S.tr('文件不存在：{p}', {'p': item.source}));
  }
  // ffmpeg 路径（桌面版探测到本机 ffmpeg 才走）：水印叠加、
  // 非 MP4 容器、超大文件。无 ffmpeg 如实回落 remux/报错。
  final lower = item.source.toLowerCase();
  final isMp4 = lower.endsWith('.mp4') ||
      lower.endsWith('.mov') ||
      lower.endsWith('.m4v');
  final wantWatermark =
      watermarkPath.isNotEmpty && File(watermarkPath).existsSync();
  final ffmpeg = await findFfmpeg();
  Future<void> viaFfmpeg({required bool transcode, required String why}) async {
    onLog?.call(S.tr('ffmpeg 推流（{w}）：{t}', {'w': why, 't': item.title}));
    await runFfmpegLoopItem(
      ffmpeg: ffmpeg!,
      input: item.source,
      watermarkPath: wantWatermark ? watermarkPath : '',
      transcode: transcode,
      emitVideo: sink.emitVideo,
      emitAudio: sink.emitAudio,
      isCancelled: isCancelled,
    );
  }

  if (wantWatermark && ffmpeg != null) {
    await viaFfmpeg(transcode: true, why: S.tr('水印叠加'));
    return;
  }
  if (wantWatermark && ffmpeg == null) {
    onLog?.call(S.tr('水印需要本机 ffmpeg，未探测到，本条不叠水印照常推流'));
  }
  if (!isMp4) {
    if (ffmpeg == null) {
      throw StreamSourceException(S.tr(
          '这个格式需要本机 ffmpeg 转码推流，未探测到 ffmpeg（放到程序同目录或加入 PATH 后重试）'));
    }
    await viaFfmpeg(transcode: true, why: S.tr('转码'));
    return;
  }
  final raf = await file.open();
  var rafClosed = false;
  try {
    final length = await raf.length();
    // moov 可能在头或尾：整文件读入索引解析最可靠；超大文件
    // 只读头尾各 16MB 拼接会让样本 offset 错位，故整读。
    // 播单本地文件通常为录像/短片，内存可接受；>512MB 如实拒绝。
    if (length > 512 * 1024 * 1024) {
      if (ffmpeg != null) {
        rafClosed = true;
        await raf.close();
        await viaFfmpeg(transcode: false, why: S.tr('大文件'));
        return;
      }
      throw StreamSourceException(
          S.tr('文件超过 512MB，无人推流暂不支持这么大的本地文件'));
    }
    final bytes = await raf.read(length);
    final Mp4Info info;
    try {
      info = parseMp4(bytes);
    } on Mp4Unsupported catch (e) {
      if (ffmpeg != null) {
        rafClosed = true;
        await raf.close();
        await viaFfmpeg(transcode: true, why: S.tr('转码'));
        return;
      }
      throw StreamSourceException(e.reason);
    }
    if (info.sps != null) {
      final dims = parseSpsDimensions(info.sps!);
      if (dims != null) {
        _logSmartFillDecision(
            dims.width, dims.height, smartFillMode, onLog);
      }
    }
    // 配乐/配音：仅无声源可直接交织 AAC 帧；源有声时混音
    // 需要解码+重编码，如实跳过（原声照常，不盖掉）。
    BgmCursor? bgmCursor;
    if (bgm != null) {
      if (info.hasAudio) {
        onLog?.call(
            S.tr('源本身有声音，配乐/配音混音需要转码管线，本条跳过配乐（原声照常）'));
      } else {
        bgmCursor = BgmCursor(bgm);
        onLog?.call(S.tr('源无声音，已铺上配乐/配音（循环）'));
      }
    }
    final videoMuxer = H264FlvMuxer();
    final audioMuxer = AacFlvMuxer();
    final throttler = _Throttler();
    var sentConfig = false;
    for (final sample in info.samples) {
      if (isCancelled()) return;
      await throttler.waitFor(sample.dtsMs);
      if (isCancelled()) return;
      if (bgmCursor != null) {
        for (final f in bgmCursor.advanceTo(sample.dtsMs)) {
          for (final tag in audioMuxer.feedFrame(f.frame, f.tsMs)) {
            sink.emitAudio(tag.ts, tag.payload);
          }
        }
      }
      final data =
          Uint8List.sublistView(bytes, sample.offset, sample.offset + sample.size);
      if (sample.isVideo) {
        final nals = <H264Nal>[];
        if (!sentConfig) {
          nals.add(H264Nal(7, info.sps!));
          nals.add(H264Nal(8, info.pps!));
          sentConfig = true;
        }
        nals.addAll(avccSampleToNals(data, info.nalLengthSize));
        for (final tag in videoMuxer.feedNals(nals, sample.dtsMs,
            compositionMs: sample.ptsMs - sample.dtsMs)) {
          sink.emitVideo(tag.ts, tag.payload);
        }
        for (final tag in videoMuxer.flush(sample.dtsMs,
            compositionMs: sample.ptsMs - sample.dtsMs)) {
          sink.emitVideo(tag.ts, tag.payload);
        }
      } else {
        final frame = AacFrame(
          data: data,
          profile: info.audioProfile,
          sampleRateIndex: info.audioSampleRateIndex,
          channels: info.audioChannels,
        );
        for (final tag in audioMuxer.feedFrame(frame, sample.ptsMs)) {
          sink.emitAudio(tag.ts, tag.payload);
        }
      }
    }
    if (bgmCursor != null && !isCancelled()) {
      for (final f in bgmCursor.finish(info.durationMs)) {
        for (final tag in audioMuxer.feedFrame(f.frame, f.tsMs)) {
          sink.emitAudio(tag.ts, tag.payload);
        }
      }
    }
  } finally {
    if (!rafClosed) await raf.close();
  }
}

Future<void> _playHls(
  LoopItem item,
  LoopPushSink sink,
  bool Function() isCancelled, {
  SmartFillMode smartFillMode = SmartFillMode.off,
  BgmTrack? bgm,
  void Function(String line)? onLog,
}) async {
  final client = http.Client();
  final demuxer = TsDemuxer();
  final annexB = AnnexBParser();
  final videoMuxer = H264FlvMuxer();
  final adts = AdtsParser();
  final audioMuxer = AacFlvMuxer();
  final keyCache = <String, List<int>>{};
  var url = item.source;
  String? mediaUrlResolved;
  SeparateAudioTrack? audioTrack;
  var nextSequence = -1;
  int? firstDtsMs;
  final throttler = _Throttler();
  // 配乐决策：首个含 PMT 的分段判定源是否有声（独立音频
  // rendition 也算有声）。无声才铺 BGM；有声如实跳过。
  BgmCursor? bgmCursor;
  var bgmDecided = bgm == null;
  var smartFillLogged = false;
  var lastEmittedTs = 0;
  try {
    while (!isCancelled()) {
      var mediaUrl = mediaUrlResolved ?? url;
      String text;
      if (mediaUrlResolved == null) {
        final res = await client
            .get(Uri.parse(url), headers: item.headers)
            .timeout(const Duration(seconds: 15));
        if (res.statusCode != 200) {
          throw StreamSourceException(
              S.tr('获取播放列表失败：HTTP {c}', {'c': '${res.statusCode}'}));
        }
        text = res.body;
        if (!text.contains('#EXTM3U')) {
          throw StreamSourceException(
              S.tr('无人推流的网络条目目前支持 HLS 源，这个地址不是 HLS 播放列表'));
        }
        final selection = selectHlsSource(text, url);
        if (selection != null) {
          mediaUrl = selection.videoUrl;
          if (selection.hasSeparateAudio) {
            audioTrack = SeparateAudioTrack(selection.audioUrl);
          }
        }
        mediaUrlResolved = mediaUrl;
        if (mediaUrl != url) {
          final r2 = await client
              .get(Uri.parse(mediaUrl), headers: item.headers)
              .timeout(const Duration(seconds: 15));
          if (r2.statusCode != 200) {
            throw StreamSourceException(
                S.tr('获取播放列表失败：HTTP {c}', {'c': '${r2.statusCode}'}));
          }
          text = r2.body;
        }
      } else {
        final res = await client
            .get(Uri.parse(mediaUrl), headers: item.headers)
            .timeout(const Duration(seconds: 15));
        if (res.statusCode != 200) {
          throw StreamSourceException(
              S.tr('获取播放列表失败：HTTP {c}', {'c': '${res.statusCode}'}));
        }
        text = res.body;
      }
      final playlist = parseMediaPlaylist(text, mediaUrl);
      if (playlist.isFmp4) {
        throw StreamSourceException(
            S.tr('无人推流目前支持 TS 分段的 HLS 源，这个源是 fMP4 格式'));
      }
      if (nextSequence < 0) {
        // 点播从头播；直播从边缘往前留 2 个分段
        nextSequence = playlist.endList
            ? playlist.mediaSequence
            : (playlist.segments.isEmpty
                ? playlist.mediaSequence
                : playlist.segments.last.sequence - 1);
        if (nextSequence < playlist.mediaSequence) {
          nextSequence = playlist.mediaSequence;
        }
      }
      var progressed = false;
      final frames = <TsFrame>[];
      for (final seg in playlist.segments) {
        if (isCancelled()) return;
        if (seg.sequence < nextSequence) continue;
        final bytes = await fetchHlsSegmentBytes(client, seg,
            headers: item.headers, keyCache: keyCache);
        nextSequence = seg.sequence + 1;
        progressed = true;
        if (!bgmDecided && tsHasVideoStream(bytes)) {
          bgmDecided = true;
          if (audioTrack != null || tsHasAudioStream(bytes)) {
            onLog?.call(S.tr(
                '源本身有声音，配乐/配音混音需要转码管线，本条跳过配乐（原声照常）'));
          } else {
            bgmCursor = BgmCursor(bgm!);
            onLog?.call(S.tr('源无声音，已铺上配乐/配音（循环）'));
          }
        }
        frames.addAll(demuxer.feed(Uint8List.fromList(bytes)));
        if (demuxer.unsupportedCodec != null && !demuxer.hasVideo) {
          throw StreamSourceException(S.tr(
              '这个源的编码是 {c}，无人推流目前只支持 H.264 + AAC',
              {'c': demuxer.unsupportedCodec!}));
        }
      }
      // 独立音频 rendition（X 等平台）：双路拉取合并，避免无声推流。
      if (audioTrack != null && !demuxer.hasAudio) {
        frames.addAll(await audioTrack.poll(
          client,
          headers: item.headers,
          keyCache: keyCache,
          liveEdge: !playlist.endList,
          sharedBasePts90k: demuxer.basePts90k,
        ));
      }
      if (frames.isNotEmpty) {
        frames.sort((a, b) => a.dtsMs.compareTo(b.dtsMs));
        for (final frame in frames) {
          if (isCancelled()) return;
          firstDtsMs ??= frame.dtsMs;
          final ts = frame.dtsMs - firstDtsMs;
          await throttler.waitFor(ts);
          if (ts > lastEmittedTs) lastEmittedTs = ts;
          if (bgmCursor != null) {
            for (final f in bgmCursor.advanceTo(ts)) {
              for (final tag in audioMuxer.feedFrame(f.frame, f.tsMs)) {
                sink.emitAudio(tag.ts < 0 ? 0 : tag.ts, tag.payload);
              }
            }
          }
          if (frame.kind == TsStreamKind.video) {
            final nals = annexB.feed(frame.payload);
            if (!smartFillLogged &&
                smartFillMode != SmartFillMode.off) {
              for (final nal in nals) {
                if (nal.type == 7) {
                  smartFillLogged = true;
                  final dims = parseSpsDimensions(nal.data);
                  if (dims != null) {
                    _logSmartFillDecision(
                        dims.width, dims.height, smartFillMode, onLog);
                  }
                  break;
                }
              }
            }
            for (final tag in videoMuxer.feedNals(nals, ts,
                compositionMs: frame.ptsMs - frame.dtsMs)) {
              sink.emitVideo(tag.ts < 0 ? 0 : tag.ts, tag.payload);
            }
          } else {
            for (final aac in adts.feed(frame.payload)) {
              for (final tag
                  in audioMuxer.feedFrame(aac, frame.ptsMs - firstDtsMs)) {
                sink.emitAudio(tag.ts < 0 ? 0 : tag.ts, tag.payload);
              }
            }
          }
        }
      }
      if (playlist.endList) {
        // 点播播完：配乐铺满到最后一帧，引擎自动下一条
        if (bgmCursor != null && !isCancelled()) {
          for (final f in bgmCursor.finish(lastEmittedTs)) {
            for (final tag in audioMuxer.feedFrame(f.frame, f.tsMs)) {
              sink.emitAudio(tag.ts < 0 ? 0 : tag.ts, tag.payload);
            }
          }
        }
        return;
      }
      if (!progressed) {
        await Future<void>.delayed(const Duration(seconds: 2));
      }
    }
  } finally {
    client.close();
  }
}
