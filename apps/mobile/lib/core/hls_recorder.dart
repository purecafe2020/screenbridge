import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import '../core/l10n.dart';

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

/// HLS 源流录制器。
///
/// 只做一件事：把 m3u8 里的 TS 分段按顺序拼成一个 .ts 文件。
/// TS 是容器流，分段字节直接拼接即为合法文件，不需要重新编码，画质无损。
///
/// 明确不支持：
/// - AES-128 加密流（#EXT-X-KEY）：需要密钥，属于另一类问题
/// - fMP4 分段（.m4s）：不能直接字节拼接
class HlsRecorder {
  HlsRecorder({this.pollInterval = const Duration(seconds: 3)});

  final Duration pollInterval;

  bool _running = false;
  IOSink? _sink;
  final Set<String> _seen = {};
  int _segments = 0;
  int _bytes = 0;
  File? _output;

  bool get isRunning => _running;
  StreamSegmentStats get stats => StreamSegmentStats(
        segments: _segments,
        bytes: _bytes,
        isLive: true,
      );

  Future<File> start(
    String playlistUrl, {
    void Function(StreamSegmentStats stats)? onProgress,
  }) async {
    if (_running) throw StreamSourceException(S.tr('已经在录制中'));

    final dir = await Directory.systemTemp.createTemp('screenbridge_hls_');
    final out = File('${dir.path}${Platform.pathSeparator}stream.ts');
    _sink = out.openWrite(mode: FileMode.writeOnlyAppend);
    _seen.clear();
    _segments = 0;
    _bytes = 0;
    _output = out;
    _running = true;

    var url = playlistUrl;

    try {
      while (_running) {
        final text = await _fetchText(url);

        if (text.contains('#EXT-X-KEY')) {
          throw StreamSourceException(
            S.tr('这个流是 AES-128 加密的，当前版本不支持'),
          );
        }

        var mediaUrl = url;
        if (text.contains('#EXT-X-STREAM-INF')) {
          mediaUrl = pickBestVariant(text, url);
        }
        final mediaText = mediaUrl == url ? text : await _fetchText(mediaUrl);

        final hasTs = mediaText.contains('.ts') ||
            mediaText.contains('.m2ts');
        final hasFmp4 =
            mediaText.contains('.m4s') || mediaText.contains('fMP4');
        if (!hasTs && hasFmp4) {
          throw StreamSourceException(
            S.tr('这个流是 fMP4 分段，当前版本只能拼 TS，暂不支持'),
          );
        }

        await _consume(mediaText, mediaUrl);
        onProgress?.call(stats);

        // 点播列表到头了，不用再轮询
        if (mediaText.contains('#EXT-X-ENDLIST')) break;

        await Future<void>.delayed(pollInterval);
      }
    } finally {
      await _sink?.close();
      _sink = null;
      _running = false;
    }

    return out;
  }

  Future<void> stop() async {
    _running = false;
  }

  Future<File?> result() async {
    if (_output == null || !_output!.existsSync()) return null;
    if (_output!.lengthSync() == 0) return null;
    return _output;
  }

  Future<void> _consume(String body, String mediaUrl) async {
    final sink = _sink;
    if (sink == null) return;

    for (final raw in body.split(RegExp(r'\r?\n'))) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) continue;

      final segmentUrl = resolveUrl(mediaUrl, line);
      if (!_seen.add(segmentUrl)) continue;

      final bytes = await _fetchBytes(segmentUrl);
      sink.add(bytes);
      _segments++;
      _bytes += bytes.length;
    }
  }

  Future<String> _fetchText(String url) async {
    final res = await http
        .get(Uri.parse(url))
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) {
      throw StreamSourceException(S.tr('获取播放列表失败：HTTP {c}', {'c': '${res.statusCode}'}));
    }
    return res.body;
  }

  Future<List<int>> _fetchBytes(String url) async {
    final res = await http
        .get(Uri.parse(url))
        .timeout(const Duration(seconds: 20));
    if (res.statusCode != 200) {
      throw StreamSourceException(S.tr('下载分段失败：HTTP {c}', {'c': '${res.statusCode}'}));
    }
    return res.bodyBytes;
  }
}
