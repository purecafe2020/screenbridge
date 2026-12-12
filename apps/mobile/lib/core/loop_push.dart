import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'flv_muxer.dart';
import 'hls_playlist.dart';
import 'hls_recorder.dart' show StreamSourceException, pickBestVariant;
import 'license.dart';
import 'live_clip.dart' show fetchHlsSegmentBytes;
import 'live_push.dart' show RelayConsent, relayGate, RelayGate;
import 'l10n.dart';
import 'mp4_demuxer.dart';
import 'rtmp.dart';
import 'ts_demuxer.dart';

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

class LoopItem {
  LoopItem({
    required this.id,
    required this.kind,
    required this.title,
    required this.source,
    this.headers = const {},
    this.enabled = true,
    this.status = '',
  });

  final String id;
  final LoopItemKind kind;
  String title;

  /// localFile = 文件路径；hlsUrl = HLS 地址。
  final String source;
  final Map<String, String> headers;
  bool enabled;

  /// 最近一次播放状态（运行时，不持久化）：如「已播完」「跳过：…」。
  String status;

  Map<String, dynamic> toJson() => {
        'id': id,
        'kind': kind.name,
        'title': title,
        'source': source,
        if (headers.isNotEmpty) 'headers': headers,
        'enabled': enabled,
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
      );
}

/// 播单持久化（仅元数据：标题/路径或地址/启用状态；无推流码）。
class LoopPlaylistStore {
  LoopPlaylistStore._();

  static const String _file = '.sb_loop_playlist.json';

  static Future<File> _f() async {
    final dir = await getApplicationDocumentsDirectory();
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

/// 推流连接断开（区别于条目源错误：断开走重连，源错误走跳过）。
class LoopConnectionException implements Exception {
  LoopConnectionException(this.message);
  final String message;
  @override
  String toString() => message;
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

  /// 新条目开始：base 推进到上一条末尾 + 小间隔。
  void beginItem() {
    _baseTs = _lastTs == 0 ? 0 : _lastTs + 100;
  }

  void emitVideo(int itemTsMs, Uint8List payload) {
    final ts = _baseTs + (itemTsMs < 0 ? 0 : itemTsMs);
    if (ts > _lastTs) _lastTs = ts;
    try {
      sendVideo(ts, payload);
    } on RtmpTargetException catch (e) {
      throw LoopConnectionException(e.message);
    }
  }

  void emitAudio(int itemTsMs, Uint8List payload) {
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
    required this.playItem,
    required this.sink,
    this.reconnect,
    this.onLog,
    this.onChanged,
    this.delay = _realDelay,
  });

  final List<LoopItem> items;
  final bool loop;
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

  void _log(String line) {
    log.add(line);
    if (log.length > 100) log.removeAt(0);
    onLog?.call(line);
    onChanged?.call();
  }

  void stop() {
    _stopped = true;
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
      while (!_stopped) {
        var playedAny = false;
        for (final item in enabled) {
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

/// 一次无人推流会话：RTMP 连接 + 播单引擎 + 保活（wakelock）。
class LoopPushSession {
  LoopPushSession._(this.target, this.engine);

  final RtmpTarget target;
  final LoopPushEngine engine;
  final PushStateMachine state = PushStateMachine();
  RtmpPublisher? _publisher;
  DateTime? _liveSince;

  static LoopPushSession? _active;
  static LoopPushSession? get active => _active;
  static bool get hasActive => _active != null && _active!.state.isActive;

  Duration get liveDuration =>
      _liveSince == null ? Duration.zero : DateTime.now().difference(_liveSince!);
  double get bitrateKbps => 0; // 播单模式不采样码率，界面显示轮次/条目

  static Future<LoopPushSession> start(
    RtmpTarget target, {
    required List<LoopItem> items,
    required bool loop,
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
    if (items.where((i) => i.enabled).isEmpty) {
      throw StreamSourceException(S.tr('播单里没有启用的条目'));
    }
    late final LoopPushSession session;
    final sink = LoopPushSink(
      sendVideo: (ts, payload) {
        final pub = session._publisher;
        if (pub == null || pub.isClosed) {
          throw RtmpTargetException(S.tr('推流连接已断开'));
        }
        pub.sendVideo(ts, payload);
      },
      sendAudio: (ts, payload) {
        final pub = session._publisher;
        if (pub == null || pub.isClosed) {
          throw RtmpTargetException(S.tr('推流连接已断开'));
        }
        pub.sendAudio(ts, payload);
      },
    );
    final engine = LoopPushEngine(
      items: items,
      loop: loop,
      sink: sink,
      playItem: playLoopItem,
      reconnect: () async {
        await session._publisher?.close();
        final pub = RtmpPublisher(target);
        session._publisher = pub;
        await pub.connectAndPublish();
      },
      onChanged: onChanged,
    );
    session = LoopPushSession._(target, engine);
    _active = session;
    PushActivity.claim(session);
    session.state.beginConnect();
    onChanged?.call();
    try {
      final pub = RtmpPublisher(target);
      session._publisher = pub;
      await pub.connectAndPublish();
      session.state.markLive();
      session._liveSince = DateTime.now();
      // 保活：推流期间保持屏幕/系统唤醒（Windows 上同时防睡眠）。
      // Android 无专用前台服务，退后台仍可能被系统回收，界面明示。
      try {
        await WakelockPlus.enable();
      } catch (_) {}
      onChanged?.call();
      unawaited(session._runEngine(onChanged));
      return session;
    } catch (e) {
      session.state.markError(e is RtmpTargetException ? e.message : '$e');
      if (identical(_active, session)) _active = null;
      PushActivity.release(session);
      onChanged?.call();
      rethrow;
    }
  }

  Future<void> _runEngine(void Function()? onChanged) async {
    await engine.run();
    // 引擎自然结束（单次播完/全部跳过）或被 stop：收尾
    if (state.phase == PushPhase.live) {
      await stop();
    }
    onChanged?.call();
  }

  Future<void> stop() async {
    if (state.phase == PushPhase.idle) return;
    state.beginStop();
    engine.stop();
    await _publisher?.close();
    _publisher = null;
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
    LoopItem item, LoopPushSink sink, bool Function() isCancelled) async {
  switch (item.kind) {
    case LoopItemKind.localFile:
      await _playLocalFile(item, sink, isCancelled);
    case LoopItemKind.hlsUrl:
      await _playHls(item, sink, isCancelled);
  }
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
    LoopItem item, LoopPushSink sink, bool Function() isCancelled) async {
  final file = File(item.source);
  if (!await file.exists()) {
    throw StreamSourceException(S.tr('文件不存在：{p}', {'p': item.source}));
  }
  final raf = await file.open();
  try {
    final length = await raf.length();
    // moov 可能在头或尾：整文件读入索引解析最可靠；超大文件
    // 只读头尾各 16MB 拼接会让样本 offset 错位，故整读。
    // 播单本地文件通常为录像/短片，内存可接受；>512MB 如实拒绝。
    if (length > 512 * 1024 * 1024) {
      throw StreamSourceException(
          S.tr('文件超过 512MB，无人推流暂不支持这么大的本地文件'));
    }
    final bytes = await raf.read(length);
    final Mp4Info info;
    try {
      info = parseMp4(bytes);
    } on Mp4Unsupported catch (e) {
      throw StreamSourceException(e.reason);
    }
    final videoMuxer = H264FlvMuxer();
    final audioMuxer = AacFlvMuxer();
    final throttler = _Throttler();
    var sentConfig = false;
    for (final sample in info.samples) {
      if (isCancelled()) return;
      await throttler.waitFor(sample.dtsMs);
      if (isCancelled()) return;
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
  } finally {
    await raf.close();
  }
}

Future<void> _playHls(
    LoopItem item, LoopPushSink sink, bool Function() isCancelled) async {
  final client = http.Client();
  final demuxer = TsDemuxer();
  final annexB = AnnexBParser();
  final videoMuxer = H264FlvMuxer();
  final adts = AdtsParser();
  final audioMuxer = AacFlvMuxer();
  final keyCache = <String, List<int>>{};
  var url = item.source;
  var nextSequence = -1;
  int? firstDtsMs;
  final throttler = _Throttler();
  try {
    while (!isCancelled()) {
      final res = await client
          .get(Uri.parse(url), headers: item.headers)
          .timeout(const Duration(seconds: 15));
      if (res.statusCode != 200) {
        throw StreamSourceException(
            S.tr('获取播放列表失败：HTTP {c}', {'c': '${res.statusCode}'}));
      }
      var text = res.body;
      if (!text.contains('#EXTM3U')) {
        throw StreamSourceException(
            S.tr('无人推流的网络条目目前支持 HLS 源，这个地址不是 HLS 播放列表'));
      }
      var mediaUrl = url;
      if (text.contains('#EXT-X-STREAM-INF')) {
        mediaUrl = pickBestVariant(text, url);
        final r2 = await client
            .get(Uri.parse(mediaUrl), headers: item.headers)
            .timeout(const Duration(seconds: 15));
        if (r2.statusCode != 200) {
          throw StreamSourceException(
              S.tr('获取播放列表失败：HTTP {c}', {'c': '${r2.statusCode}'}));
        }
        text = r2.body;
        url = mediaUrl;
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
      for (final seg in playlist.segments) {
        if (isCancelled()) return;
        if (seg.sequence < nextSequence) continue;
        final bytes = await fetchHlsSegmentBytes(client, seg,
            headers: item.headers, keyCache: keyCache);
        nextSequence = seg.sequence + 1;
        progressed = true;
        final frames = demuxer.feed(Uint8List.fromList(bytes));
        if (demuxer.unsupportedCodec != null && !demuxer.hasVideo) {
          throw StreamSourceException(S.tr(
              '这个源的编码是 {c}，无人推流目前只支持 H.264 + AAC',
              {'c': demuxer.unsupportedCodec!}));
        }
        frames.sort((a, b) => a.dtsMs.compareTo(b.dtsMs));
        for (final frame in frames) {
          if (isCancelled()) return;
          firstDtsMs ??= frame.dtsMs;
          final ts = frame.dtsMs - firstDtsMs;
          await throttler.waitFor(ts);
          if (frame.kind == TsStreamKind.video) {
            final nals = annexB.feed(frame.payload);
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
      if (playlist.endList) return; // 点播播完，引擎自动下一条
      if (!progressed) {
        await Future<void>.delayed(const Duration(seconds: 2));
      }
    }
  } finally {
    client.close();
  }
}
