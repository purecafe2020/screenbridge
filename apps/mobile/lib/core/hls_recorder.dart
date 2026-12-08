import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import '../core/l10n.dart';
import 'hls_playlist.dart';

/// 从 M3U 播放列表里解析出的一个频道。
class StreamChannel {
  const StreamChannel({required this.name, required this.url, this.group = ''});

  final String name;
  final String url;
  final String group;
}

/// 解析 M3U/M3U8 文本。
///
/// 支持两种形态：
/// 1. #EXTINF 频道列表（IPTV 服务商给的播放列表）
/// 2. #EXT-X-STREAM-INF master playlist（单个视频的多码率清单）
List<StreamChannel> parseM3u(String body, String baseUrl) {
  final lines = body
      .split(RegExp(r'\r?\n'))
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList(growable: false);

  final channels = <StreamChannel>[];
  String? pendingName;
  String? pendingGroup;

  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    if (line.startsWith('#EXTINF:')) {
      var rest = line.substring('#EXTINF:'.length);
      // #EXTINF:-1 tvg-name="xxx" group-title="yyy",频道名
      final comma = rest.lastIndexOf(',');
      if (comma >= 0) rest = rest.substring(comma + 1);
      pendingName = rest.trim();
      final g = RegExp(r'group-title="([^"]*)"').firstMatch(line);
      pendingGroup = g?.group(1) ?? '';
      continue;
    }

    if (line.startsWith('#')) continue;
    if (pendingName == null) continue;

    channels.add(StreamChannel(
      name: pendingName,
      url: resolveUrl(baseUrl, line),
      group: pendingGroup ?? '',
    ));
    pendingName = null;
    pendingGroup = null;
  }

  if (channels.isEmpty && lines.any((l) => l.startsWith('#EXT-X-STREAM-INF'))) {
    // 单个视频的 master playlist：交给录制时选最高码率
    channels.add(StreamChannel(name: S.tr('主视频'), url: ''));
  }

  return channels;
}

/// 从 master playlist 中选出带宽最高的变体。
String pickBestVariant(String body, String baseUrl) {
  final lines = body.split(RegExp(r'\r?\n'));
  String? best;
  var bestBw = -1;

  for (var i = 0; i < lines.length; i++) {
    final line = lines[i].trim();
    if (!line.startsWith('#EXT-X-STREAM-INF')) continue;
    final m = RegExp(r'BANDWIDTH=(\d+)').firstMatch(line);
    final bw = int.tryParse(m?.group(1) ?? '') ?? 0;
    if (i + 1 < lines.length) {
      final next = lines[i + 1].trim();
      if (next.isNotEmpty && !next.startsWith('#') && bw > bestBw) {
        bestBw = bw;
        best = next;
      }
    }
  }

  if (best == null) throw StreamSourceException(S.tr('这个播放列表里没有可用的视频流'));
  return resolveUrl(baseUrl, best);
}

String resolveUrl(String base, String ref) {
  if (ref.startsWith('http://') || ref.startsWith('https://')) return ref;
  return Uri.parse(base).resolve(ref).toString();
}

class StreamSourceException implements Exception {
  const StreamSourceException(this.message);

  final String message;

  @override
  String toString() => message;
}

class StreamSegmentStats {
  const StreamSegmentStats({
    required this.segments,
    required this.bytes,
    required this.isLive,
  });

  final int segments;
  final int bytes;
  final bool isLive;
}


/// HLS 源流录制器（v2）。
///
/// 做什么：把媒体播放列表的分段按顺序无重编码拼成一个文件。
/// - TS 分段 → stream.ts（字节拼接即合法 TS）
/// - fMP4/CMAF → stream.mp4（EXT-X-MAP 初始化段在最前，其后 m4s 顺序拼接）
/// - AES-128 加密分段 → 下载密钥（按 URI 缓存）后逐段解密再拼接；
///   SAMPLE-AES 等其它加密方式如实报错
///
/// 相比旧版的变化：
/// - 按 #EXT-X-MEDIA-SEQUENCE 跟踪直播分段（旧版按 URL 去重，同一 URL
///   内容更新时会漏段）；
/// - 分段先并发预取到临时文件（默认 4 路），再按序落盘，内存不整段驻留；
/// - 支持 #EXT-X-BYTERANGE 单文件分段。
class HlsRecorder {
  HlsRecorder({
    this.pollInterval = const Duration(seconds: 3),
    this.concurrency = 4,
  });

  final Duration pollInterval;
  final int concurrency;

  bool _running = false;
  IOSink? _sink;
  int _segments = 0;
  int _bytes = 0;
  bool _isLive = true;
  File? _output;
  Directory? _workDir;
  int _nextSequence = -1; // 下一个待录分段的序号；-1 = 尚未定位
  bool _initWritten = false;
  final Map<String, List<int>> _keyCache = {};
  final http.Client _client = http.Client();

  bool get isRunning => _running;
  StreamSegmentStats get stats => StreamSegmentStats(
        segments: _segments,
        bytes: _bytes,
        isLive: _isLive,
      );

  Future<File> start(
    String playlistUrl, {
    void Function(StreamSegmentStats stats)? onProgress,
  }) async {
    if (_running) throw StreamSourceException(S.tr('已经在录制中'));

    _workDir = await Directory.systemTemp.createTemp('screenbridge_hls_');
    _segments = 0;
    _bytes = 0;
    _isLive = true;
    _nextSequence = -1;
    _initWritten = false;
    _keyCache.clear();
    _running = true;

    var url = playlistUrl;

    try {
      while (_running) {
        final text = await _fetchText(url);

        var mediaUrl = url;
        var mediaText = text;
        if (text.contains('#EXT-X-STREAM-INF')) {
          mediaUrl = pickBestVariant(text, url);
          mediaText = await _fetchText(mediaUrl);
        }

        final playlist = parseMediaPlaylist(mediaText, mediaUrl);
        _isLive = !playlist.endList;
        await _openOutput(playlist.isFmp4);
        await _consumeNewSegments(playlist);
        onProgress?.call(stats);

        if (playlist.endList) break;
        await Future<void>.delayed(pollInterval);
      }
    } finally {
      await _sink?.close();
      _sink = null;
      _running = false;
      _client.close();
    }

    return _output!;
  }

  Future<void> stop() async {
    _running = false;
  }

  Future<File?> result() async {
    if (_output == null || !_output!.existsSync()) return null;
    if (_output!.lengthSync() == 0) return null;
    return _output;
  }

  Future<void> _openOutput(bool isFmp4) async {
    if (_output != null) return;
    final name = isFmp4 ? 'stream.mp4' : 'stream.ts';
    _output = File('${_workDir!.path}${Platform.pathSeparator}$name');
    _sink = _output!.openWrite(mode: FileMode.writeOnlyAppend);
  }

  /// 录下播放列表里序号 >= _nextSequence 的分段（首次从列表头开始）。
  Future<void> _consumeNewSegments(MediaPlaylist playlist) async {
    // fMP4：初始化段只写一次，且必须在所有媒体分段之前
    if (playlist.initSegment != null && !_initWritten) {
      final initBytes = await _fetchSegmentBytes(playlist.initSegment!);
      _sink!.add(initBytes);
      _bytes += initBytes.length;
      _initWritten = true;
    }

    if (_nextSequence < 0) {
      _nextSequence = playlist.mediaSequence;
    }
    final fresh = playlist.segments
        .where((s) => s.sequence >= _nextSequence)
        .toList();
    if (fresh.isEmpty) return;

    // 并发预取到临时文件，再按序处理（解密/拼接），保证顺序与低内存
    var index = 0;
    while (index < fresh.length && _running) {
      final batch = fresh.skip(index).take(concurrency).toList();
      final files = await Future.wait(
        batch.map((s) => _prefetch(s)),
      );
      for (var i = 0; i < batch.length; i++) {
        final seg = batch[i];
        List<int> bytes = await files[i].readAsBytes();
        if (seg.key != null) {
          bytes = await _decrypt(seg, bytes);
        }
        _sink!.add(bytes);
        _segments++;
        _bytes += bytes.length;
        _nextSequence = seg.sequence + 1;
        await files[i].delete().catchError((_) => files[i]);
      }
      index += batch.length;
    }
    await _sink!.flush();
  }

  Future<File> _prefetch(HlsSegment seg) async {
    final tmp = File(
        '${_workDir!.path}${Platform.pathSeparator}seg_${seg.sequence}.part');
    final sink = tmp.openWrite();
    try {
      final req = http.Request('GET', Uri.parse(seg.url));
      if (seg.byteRangeLength != null) {
        final start = seg.byteRangeOffset ?? 0;
        req.headers['range'] =
            'bytes=$start-${start + seg.byteRangeLength! - 1}';
      }
      final res = await _client.send(req).timeout(const Duration(seconds: 30));
      if (res.statusCode != 200 && res.statusCode != 206) {
        throw StreamSourceException(
            S.tr('下载分段失败：HTTP {c}', {'c': '${res.statusCode}'}));
      }
      await res.stream.listen(sink.add).asFuture();
    } finally {
      await sink.close();
    }
    return tmp;
  }

  Future<List<int>> _fetchSegmentBytes(HlsSegment seg) async {
    final f = await _prefetch(seg);
    try {
      return await f.readAsBytes();
    } finally {
      await f.delete().catchError((_) => f);
    }
  }

  Future<List<int>> _decrypt(HlsSegment seg, List<int> cipherBytes) async {
    final key = seg.key!;
    if (key.method == 'NONE') return cipherBytes;
    if (!key.isAes128) {
      throw StreamSourceException(
          S.tr('这个流用的是 {m} 加密，当前只支持 AES-128', {'m': key.method}));
    }
    if (key.uri == null) {
      throw StreamSourceException(S.tr('加密流缺少密钥地址'));
    }
    final keyBytes = await _keyFor(key.uri!);
    return decryptAes128Segment(cipherBytes, keyBytes, key, seg.sequence);
  }

  Future<List<int>> _keyFor(String uri) async {
    final cached = _keyCache[uri];
    if (cached != null) return cached;
    final res = await _client
        .get(Uri.parse(uri))
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) {
      throw StreamSourceException(
          S.tr('获取密钥失败：HTTP {c}', {'c': '${res.statusCode}'}));
    }
    _keyCache[uri] = res.bodyBytes;
    return res.bodyBytes;
  }

  Future<String> _fetchText(String url) async {
    final res = await _client
        .get(Uri.parse(url))
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) {
      throw StreamSourceException(S.tr('获取播放列表失败：HTTP {c}', {'c': '${res.statusCode}'}));
    }
    return res.body;
  }
}
