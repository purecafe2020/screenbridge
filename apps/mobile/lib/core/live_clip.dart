import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'hls_playlist.dart';
import 'hls_recorder.dart' show StreamSourceException, pickBestVariant;
import 'l10n.dart';

/// 直播切片窗口选择（纯逻辑，可测）：从尾部往前累加分段时长，
/// 选出覆盖 [targetSec] 的最少分段，返回起始下标。
/// 分段时长未知（0）时按 [fallbackSec] 估算。
int selectClipWindowStart(
  List<double> durationsSec,
  double targetSec, {
  double fallbackSec = 6,
}) {
  if (durationsSec.isEmpty) return 0;
  var acc = 0.0;
  for (var i = durationsSec.length - 1; i >= 0; i--) {
    acc += durationsSec[i] > 0 ? durationsSec[i] : fallbackSec;
    if (acc >= targetSec) return i;
  }
  return 0;
}

/// 窗口实际覆盖秒数（纯逻辑）。
double clipWindowSeconds(
  List<double> durationsSec,
  int start, {
  double fallbackSec = 6,
}) {
  var acc = 0.0;
  for (var i = start; i < durationsSec.length; i++) {
    acc += durationsSec[i] > 0 ? durationsSec[i] : fallbackSec;
  }
  return acc;
}

/// 下载一个 HLS 分段字节（含 byte-range 与 AES-128 解密）。
/// 切片缓冲与转推管线共用；密钥缓存由调用方传入复用。
Future<List<int>> fetchHlsSegmentBytes(
  http.Client client,
  HlsSegment seg, {
  Map<String, String> headers = const {},
  required Map<String, List<int>> keyCache,
}) async {
  final req = http.Request('GET', Uri.parse(seg.url));
  req.headers.addAll(headers);
  if (seg.byteRangeLength != null) {
    final start = seg.byteRangeOffset ?? 0;
    req.headers['range'] =
        'bytes=$start-${start + seg.byteRangeLength! - 1}';
  }
  final res = await client.send(req).timeout(const Duration(seconds: 30));
  if (res.statusCode != 200 && res.statusCode != 206) {
    throw StreamSourceException(
        S.tr('下载分段失败：HTTP {c}', {'c': '${res.statusCode}'}));
  }
  final bytes = await res.stream.toBytes();
  final key = seg.key;
  if (key == null || key.method == 'NONE') return bytes;
  if (!key.isAes128) {
    throw StreamSourceException(
        S.tr('这个流用的是 {m} 加密，当前只支持 AES-128', {'m': key.method}));
  }
  if (key.uri == null) {
    throw StreamSourceException(S.tr('加密流缺少密钥地址'));
  }
  var keyBytes = keyCache[key.uri!];
  if (keyBytes == null) {
    final kres = await client
        .get(Uri.parse(key.uri!), headers: headers)
        .timeout(const Duration(seconds: 15));
    if (kres.statusCode != 200) {
      throw StreamSourceException(
          S.tr('获取密钥失败：HTTP {c}', {'c': '${kres.statusCode}'}));
    }
    keyBytes = kres.bodyBytes;
    keyCache[key.uri!] = keyBytes;
  }
  return decryptAes128Segment(bytes, keyBytes, key, seg.sequence);
}

/// 直播切片环形缓冲：播放直播 HLS 时在后台持续缓存最近的分段，
/// 点「切片」即把最近约 60 秒拼成文件（分段边界对齐，实际时长
/// 以分段粒度为准并如实回报）。
///
/// 边界：
/// - 只缓存用户正在播放的这一条流；停播/切频道即清空删除；
/// - 缓冲上限 [maxBufferSec] 秒，超限删最旧分段，不无限占空间；
/// - SAMPLE-AES 等保护方案如实报错（与录制同一底线）。
class LiveClipBuffer {
  LiveClipBuffer({
    this.maxBufferSec = 150,
    this.pollInterval = const Duration(seconds: 3),
  });

  final double maxBufferSec;
  final Duration pollInterval;

  bool _running = false;
  Directory? _dir;
  final List<_CachedSegment> _segments = [];
  List<int>? _initBytes;
  bool _isFmp4 = false;
  int _nextSequence = -1;
  final Map<String, List<int>> _keyCache = {};
  http.Client? _client;
  String? lastError;

  bool get isRunning => _running;
  double get bufferedSeconds =>
      _segments.fold(0.0, (a, s) => a + (s.durationSec > 0 ? s.durationSec : 6));
  int get segmentCount => _segments.length;

  /// 开始缓存。重复调用先停旧的。失败不抛（缓冲是锦上添花，
  /// 不能拖垮播放），错误记在 [lastError] 供切片时如实提示。
  Future<void> start(
    String playlistUrl, {
    Map<String, String> headers = const {},
  }) async {
    await stop();
    _running = true;
    lastError = null;
    _client = http.Client();
    _dir = await Directory.systemTemp.createTemp('screenbridge_clip_');
    unawaited(_loop(playlistUrl, headers));
  }

  Future<void> _loop(String playlistUrl, Map<String, String> headers) async {
    final client = _client!;
    var url = playlistUrl;
    try {
      while (_running) {
        final text = await _fetchText(client, url, headers);
        var mediaUrl = url;
        var mediaText = text;
        if (text.contains('#EXT-X-STREAM-INF')) {
          mediaUrl = pickBestVariant(text, url);
          mediaText = await _fetchText(client, mediaUrl, headers);
          url = mediaUrl; // 后续直接轮询媒体列表
        }
        final playlist = parseMediaPlaylist(mediaText, mediaUrl);
        _isFmp4 = playlist.isFmp4;
        if (playlist.initSegment != null && _initBytes == null) {
          _initBytes = await fetchHlsSegmentBytes(
            client,
            playlist.initSegment!,
            headers: headers,
            keyCache: _keyCache,
          );
        }
        if (_nextSequence < 0) {
          // 直播只缓存尾部：从能覆盖缓冲上限的最早分段开始，
          // 不把整个窗口期都下载一遍。
          final durations =
              playlist.segments.map((s) => s.durationSec).toList();
          final startIdx = selectClipWindowStart(durations, maxBufferSec);
          _nextSequence = playlist.segments.isEmpty
              ? playlist.mediaSequence
              : playlist.segments[startIdx].sequence;
        }
        for (final seg in playlist.segments) {
          if (!_running) return;
          if (seg.sequence < _nextSequence) continue;
          final bytes = await fetchHlsSegmentBytes(
            client,
            seg,
            headers: headers,
            keyCache: _keyCache,
          );
          final file = File(
              '${_dir!.path}${Platform.pathSeparator}seg_${seg.sequence}.part');
          await file.writeAsBytes(bytes);
          _segments.add(_CachedSegment(
            sequence: seg.sequence,
            durationSec: seg.durationSec,
            file: file,
          ));
          _nextSequence = seg.sequence + 1;
          _prune();
        }
        if (playlist.endList) break;
        await Future<void>.delayed(pollInterval);
      }
    } catch (e) {
      lastError = e is StreamSourceException ? e.message : '$e';
    }
  }

  void _prune() {
    while (_segments.length > 1 && bufferedSeconds > maxBufferSec) {
      final old = _segments.removeAt(0);
      old.file.delete().catchError((_) => old.file);
    }
  }

  /// 截取最近 [targetSec] 秒，拼成文件返回 (文件, 实际秒数)。
  /// 缓冲不足时有多少截多少；完全没有时抛错如实说明。
  Future<(File, double)> clipLast(double targetSec) async {
    if (_segments.isEmpty) {
      throw StreamSourceException(lastError ??
          S.tr('切片缓冲还没准备好，直播播放几秒后再试'));
    }
    final durations = _segments.map((s) => s.durationSec).toList();
    final start = selectClipWindowStart(durations, targetSec);
    final actual = clipWindowSeconds(durations, start);
    final ext = _isFmp4 ? 'mp4' : 'ts';
    final out = File(
      '${Directory.systemTemp.path}${Platform.pathSeparator}'
      'sb_clip_${DateTime.now().millisecondsSinceEpoch}.$ext',
    );
    final sink = out.openWrite();
    try {
      if (_isFmp4 && _initBytes != null) sink.add(_initBytes!);
      for (var i = start; i < _segments.length; i++) {
        sink.add(await _segments[i].file.readAsBytes());
      }
    } finally {
      await sink.close();
    }
    return (out, actual);
  }

  Future<void> stop() async {
    _running = false;
    _client?.close();
    _client = null;
    _segments.clear();
    _initBytes = null;
    _nextSequence = -1;
    _keyCache.clear();
    final dir = _dir;
    _dir = null;
    if (dir != null) {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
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
}

class _CachedSegment {
  const _CachedSegment({
    required this.sequence,
    required this.durationSec,
    required this.file,
  });
  final int sequence;
  final double durationSec;
  final File file;
}
