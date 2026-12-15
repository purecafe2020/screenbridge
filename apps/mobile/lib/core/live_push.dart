import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'adb_bridge.dart';
import 'flv_muxer.dart';
import 'hls_playlist.dart';
import 'hls_recorder.dart' show StreamSourceException;
import 'license.dart';
import 'live_clip.dart' show SeparateAudioTrack, fetchHlsSegmentBytes;
import 'l10n.dart';
import 'rtmp.dart';
import 'ts_demuxer.dart';

/// 转推（把解析到的直播流推到用户自己的 RTMP 地址）的合规闸门。
///
/// 风险规避落点（与 docs/parsing-compliance.md 对照）：
/// 1. 注册版功能（License.canRelayStream），免费版只看到升级引导；
/// 2. 首次使用必须显式确认：只转推自己有权分发的内容、版权责任
///    自负；确认结果持久化，之后不再打扰；
/// 3. 来源只能是用户自己解析输入的那一条流，目标只能是用户自己
///    填写的 RTMP 地址+推流码；无内置源、无平台账号打通；
/// 4. 同时只允许一路转推；不落盘保存转推内容（仅内存瞬时缓冲）。
enum RelayGate { ok, needsPro, needsConsent }

/// 纯判定（可测）。
RelayGate relayGate({required bool isPro, required bool consented}) {
  if (!isPro) return RelayGate.needsPro;
  if (!consented) return RelayGate.needsConsent;
  return RelayGate.ok;
}

class RelayConsent {
  RelayConsent._();

  static const String _consentFile = '.sb_relay_consent';
  static bool _consented = false;
  static bool get consented => _consented;

  static Future<File> _file() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}${Platform.pathSeparator}$_consentFile');
  }

  static Future<void> load() async {
    try {
      _consented = (await _file()).existsSync();
    } catch (_) {}
  }

  static Future<void> grant() async {
    _consented = true;
    try {
      await (await _file()).writeAsString('ok');
    } catch (_) {}
  }
}

/// 推流服务器地址记忆：只存地址，**推流码永不落盘**
/// （B 站等平台推流码每次开播都会变，存下来也没用，还增加泄漏面）。
class PushTargetStore {
  PushTargetStore._();

  static const String _file = '.sb_push_server';

  static Future<String> loadServer() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final f = File('${dir.path}${Platform.pathSeparator}$_file');
      if (f.existsSync()) return f.readAsStringSync().trim();
    } catch (_) {}
    return '';
  }

  static Future<void> saveServer(String serverUrl) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      await File('${dir.path}${Platform.pathSeparator}$_file')
          .writeAsString(serverUrl.trim());
    } catch (_) {}
  }
}

enum PushSourceKind { tvScreen, relayStream }

/// 一次推流会话的编排：状态机 + 数据源 + RTMP 发布端。
/// 全局同时只允许一路（电视推流与转推互斥），由 [active] 把关。
class LivePushSession {
  LivePushSession._(this.kind, this.target);

  final PushSourceKind kind;
  final RtmpTarget target;
  final PushStateMachine state = PushStateMachine();

  RtmpPublisher? _publisher;
  StreamSubscription<Uint8List>? _tvSub;
  bool _relayRunning = false;
  DateTime? _liveSince;
  int _bytesAtLastSample = 0;
  DateTime? _lastSampleAt;
  double _bitrateKbps = 0;

  static LivePushSession? _active;
  static LivePushSession? get active => _active;
  static bool get hasActive => _active != null && _active!.state.isActive;

  Duration get liveDuration =>
      _liveSince == null ? Duration.zero : DateTime.now().difference(_liveSince!);
  double get bitrateKbps {
    final pub = _publisher;
    if (pub == null || state.phase != PushPhase.live) return 0;
    final now = DateTime.now();
    final last = _lastSampleAt;
    if (last != null) {
      final dt = now.difference(last).inMilliseconds;
      if (dt >= 1000) {
        _bitrateKbps =
            (pub.bytesSent - _bytesAtLastSample) * 8 / dt; // kbps
        _bytesAtLastSample = pub.bytesSent;
        _lastSampleAt = now;
      }
    } else {
      _lastSampleAt = now;
      _bytesAtLastSample = pub.bytesSent;
    }
    return _bitrateKbps;
  }

  /// 电视画面推流（免费基本功能）：电视 screenrecord 裸 H.264 →
  /// FLV 封装 → RTMP。无音频（screenrecord 不采集声音），界面明示。
  static Future<LivePushSession> startTvPush(
    RtmpTarget target, {
    required AdbBridge adb,
    int bitRate = 4000000,
    void Function()? onChanged,
  }) async {
    _ensureNoActive();
    final session = LivePushSession._(PushSourceKind.tvScreen, target);
    PushActivity.claim(session);
    _active = session;
    session.state.beginConnect();
    onChanged?.call();
    try {
      final publisher = RtmpPublisher(target);
      session._publisher = publisher;
      await publisher.connectAndPublish();
      // 先订阅字节流再启动电视端，避免丢掉开头的 SPS/PPS/IDR
      final parser = AnnexBParser();
      final muxer = H264FlvMuxer();
      final startedAt = DateTime.now();
      var lastTs = 0;
      session._tvSub = adb.tvStreamBytes().listen(
        (chunk) {
          try {
            final nals = parser.feed(chunk);
            if (nals.isEmpty) return;
            var ts = DateTime.now().difference(startedAt).inMilliseconds;
            if (ts < lastTs) ts = lastTs;
            lastTs = ts;
            for (final tag in muxer.feedNals(nals, ts)) {
              publisher.sendVideo(tag.ts < 0 ? 0 : tag.ts, tag.payload);
            }
          } catch (e) {
            session._fail('$e', onChanged);
          }
        },
        onError: (Object e) => session._fail('$e', onChanged),
      );
      await adb.tvStreamStart(bitRate: bitRate);
      session.state.markLive();
      session._liveSince = DateTime.now();
      onChanged?.call();
      return session;
    } catch (e) {
      session.state.markError(_friendly(e));
      await session._tvSub?.cancel();
      session._tvSub = null;
      await session._publisher?.close();
      session._publisher = null;
      try {
        await adb.tvStreamStop();
      } catch (_) {}
      if (identical(_active, session)) _active = null;
      PushActivity.release(session);
      onChanged?.call();
      rethrow;
    }
  }

  /// 解析流转推（注册版）：用户解析到的 HLS 直播流 → TS 解复用 →
  /// FLV 封装 → 用户自己的 RTMP 地址。调用前必须过 [relayGate]。
  static Future<LivePushSession> startRelay(
    RtmpTarget target, {
    required String sourceUrl,
    Map<String, String> sourceHeaders = const {},
    void Function()? onChanged,
    double startOffsetSec = 0,
  }) async {
    _ensureNoActive();
    final gate = relayGate(isPro: License.isPro, consented: RelayConsent.consented);
    if (gate != RelayGate.ok) {
      throw StreamSourceException(gate == RelayGate.needsPro
          ? S.tr('转推是注册版功能')
          : S.tr('请先确认转推合规声明'));
    }
    final session = LivePushSession._(PushSourceKind.relayStream, target);
    PushActivity.claim(session);
    _active = session;
    session.state.beginConnect();
    onChanged?.call();
    try {
      final publisher = RtmpPublisher(target);
      session._publisher = publisher;
      await publisher.connectAndPublish();
      session.state.markLive();
      session._liveSince = DateTime.now();
      onChanged?.call();
      session._relayRunning = true;
      unawaited(session._relayLoop(sourceUrl, sourceHeaders, onChanged,
          startOffsetSec: startOffsetSec));
      return session;
    } catch (e) {
      session.state.markError(_friendly(e));
      if (identical(_active, session)) _active = null;
      PushActivity.release(session);
      onChanged?.call();
      rethrow;
    }
  }

  Future<void> _relayLoop(
    String sourceUrl,
    Map<String, String> headers,
    void Function()? onChanged, {
    double startOffsetSec = 0,
  }) async {
    final publisher = _publisher!;
    final client = http.Client();
    final demuxer = TsDemuxer();
    final annexB = AnnexBParser();
    final videoMuxer = H264FlvMuxer();
    final adts = AdtsParser();
    final audioMuxer = AacFlvMuxer();
    final keyCache = <String, List<int>>{};
    var url = sourceUrl;
    String? mediaUrlResolved;
    SeparateAudioTrack? audioTrack;
    var nextSequence = -1;
    DateTime? firstFrameAt;
    int? firstDtsMs;
    try {
      while (_relayRunning) {
        var mediaUrl = mediaUrlResolved ?? url;
        String mediaText;
        if (mediaUrlResolved == null) {
          final text = await _fetchText(client, url, headers);
          if (!text.contains('#EXTM3U')) {
            throw StreamSourceException(
                S.tr('转推目前支持 HLS 直播源，这个地址不是 HLS 播放列表'));
          }
          final selection = selectHlsSource(text, url);
          if (selection != null) {
            mediaUrl = selection.videoUrl;
            if (selection.hasSeparateAudio) {
              audioTrack = SeparateAudioTrack(selection.audioUrl);
            }
          }
          mediaUrlResolved = mediaUrl;
          mediaText = mediaUrl == url
              ? text
              : await _fetchText(client, mediaUrl, headers);
        } else {
          mediaText = await _fetchText(client, mediaUrl, headers);
        }
        final playlist = parseMediaPlaylist(mediaText, mediaUrl);
        if (playlist.isFmp4) {
          throw StreamSourceException(
              S.tr('转推目前支持 TS 分段的 HLS 直播源，这个源是 fMP4 格式'));
        }
        if (nextSequence < 0) {
          if (playlist.endList && startOffsetSec > 0) {
            // 点播从当前播放点推：按累计时长跳到覆盖该
            // 位置的分段；直播忽略偏移走直播边缘。
            nextSequence =
                hlsSequenceAtOffset(playlist.segments, startOffsetSec);
          } else {
            // 从直播边缘往前留 2 个分段做缓冲，不从窗口头开始追
            nextSequence = playlist.segments.isEmpty
                ? playlist.mediaSequence
                : playlist.segments.last.sequence - 1;
          }
          if (nextSequence < playlist.mediaSequence) {
            nextSequence = playlist.mediaSequence;
          }
        }
        var progressed = false;
        final frames = <TsFrame>[];
        for (final seg in playlist.segments) {
          if (!_relayRunning) return;
          if (seg.sequence < nextSequence) continue;
          final bytes = await fetchHlsSegmentBytes(
            client,
            seg,
            headers: headers,
            keyCache: keyCache,
          );
          nextSequence = seg.sequence + 1;
          progressed = true;
          frames.addAll(demuxer.feed(Uint8List.fromList(bytes)));
          if (demuxer.unsupportedCodec != null && !demuxer.hasVideo) {
            throw StreamSourceException(S.tr(
                '这个源的编码是 {c}，转推目前只支持 H.264 + AAC',
                {'c': demuxer.unsupportedCodec!}));
          }
        }
        // 独立音频 rendition（X 等平台）：双路拉取合并，
        // 否则推到直播间的只有画面没有声音。
        if (audioTrack != null && !demuxer.hasAudio) {
          frames.addAll(await audioTrack.poll(
            client,
            headers: headers,
            keyCache: keyCache,
            liveEdge: true,
            sharedBasePts90k: demuxer.basePts90k,
          ));
        }
        if (frames.isNotEmpty) {
          frames.sort((a, b) => a.dtsMs.compareTo(b.dtsMs));
          for (final frame in frames) {
            if (!_relayRunning) return;
            firstFrameAt ??= DateTime.now();
            firstDtsMs ??= frame.dtsMs;
            // 按源时间戳节流发送（留 1.5 秒提前量吸收抖动），
            // 避免一口气把缓冲分段全推过去导致服务器丢帧。
            final dueMs = frame.dtsMs - firstDtsMs - 1500;
            final elapsedMs =
                DateTime.now().difference(firstFrameAt).inMilliseconds;
            if (dueMs > elapsedMs) {
              await Future<void>.delayed(
                  Duration(milliseconds: dueMs - elapsedMs));
            }
            if (frame.kind == TsStreamKind.video) {
              final nals = annexB.feed(frame.payload);
              final tags = videoMuxer.feedNals(
                nals,
                frame.dtsMs - firstDtsMs,
                compositionMs: frame.ptsMs - frame.dtsMs,
              );
              for (final tag in tags) {
                publisher.sendVideo(tag.ts < 0 ? 0 : tag.ts, tag.payload);
              }
            } else {
              for (final aac in adts.feed(frame.payload)) {
                for (final tag
                    in audioMuxer.feedFrame(aac, frame.ptsMs - firstDtsMs)) {
                  publisher.sendAudio(tag.ts < 0 ? 0 : tag.ts, tag.payload);
                }
              }
            }
          }
        }
        if (playlist.endList) {
          throw StreamSourceException(S.tr('源直播已结束，转推停止'));
        }
        if (!progressed) {
          await Future<void>.delayed(const Duration(seconds: 2));
        }
      }
    } catch (e) {
      if (_relayRunning) _fail(_friendly(e), onChanged);
    } finally {
      client.close();
    }
  }

  Future<String> _fetchText(
      http.Client client, String url, Map<String, String> headers) async {
    final res = await client
        .get(Uri.parse(url), headers: headers)
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) {
      throw StreamSourceException(
          S.tr('获取播放列表失败：HTTP {c}', {'c': '${res.statusCode}'}));
    }
    return res.body;
  }

  void _fail(String message, void Function()? onChanged) {
    if (state.phase == PushPhase.error ||
        state.phase == PushPhase.idle ||
        state.phase == PushPhase.stopping) {
      return;
    }
    state.markError(message);
    unawaited(stop());
    onChanged?.call();
  }

  /// 停止推流并清理（电视端 screenrecord 一并停掉）。
  Future<void> stop({AdbBridge? adb}) async {
    if (state.phase == PushPhase.idle) return;
    state.beginStop();
    _relayRunning = false;
    await _tvSub?.cancel();
    _tvSub = null;
    if (kind == PushSourceKind.tvScreen) {
      await (adb ?? AdbBridge()).tvStreamStop();
    }
    await _publisher?.close();
    _publisher = null;
    if (state.phase != PushPhase.error) state.markStopped();
    if (identical(_active, this)) _active = null;
    PushActivity.release(this);
  }

  static void _ensureNoActive() {
    if (hasActive || PushActivity.busy) {
      throw StreamSourceException(S.tr('已有一路推流在进行，先停止当前推流'));
    }
  }

  static String _friendly(Object e) {
    if (e is HandshakeException || e is TlsException) {
      return friendlyRtmpConnectError(e, secure: true);
    }
    if (e is RtmpTargetException) return e.message;
    if (e is StreamSourceException) return e.message;
    if (e is AdbException) return e.message;
    return '$e';
  }
}
