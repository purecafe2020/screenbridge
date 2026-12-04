import 'dart:io';

import 'package:http/http.dart' as http;

import 'adb_bridge.dart';
import 'hls_recorder.dart';

/// 从 HLS 源流取一帧截图。
///
/// 思路：下载播放列表里最近的一个 TS 分段到本地，
/// 再交给 Android 的 MediaMetadataRetriever 解码出画面。
/// 不引入 ffmpeg，APK 不增大。
class StreamFrameGrabber {
  static Future<String> capture(String playlistUrl) async {
    final text = await _get(playlistUrl);

    var mediaUrl = playlistUrl;
    var mediaText = text;
    if (text.contains('#EXT-X-STREAM-INF')) {
      mediaUrl = pickBestVariant(text, playlistUrl);
      mediaText = await _get(mediaUrl);
    }

    if (mediaText.contains('#EXT-X-KEY')) {
      throw const StreamSourceException('这个流是 AES-128 加密的，截图暂不支持');
    }
    final isTs = mediaText.contains('.ts') || mediaText.contains('.m2ts');
    if (!isTs) {
      throw const StreamSourceException('这个流不是 TS 分段，截图暂不支持');
    }

    String? firstSegment;
    for (final raw in mediaText.split(RegExp(r'\r?\n'))) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      firstSegment = resolveUrl(mediaUrl, line);
      break;
    }
    if (firstSegment == null) {
      throw const StreamSourceException('播放列表里没有可截取的分段');
    }

    final res = await http
        .get(Uri.parse(firstSegment))
        .timeout(const Duration(seconds: 20));
    if (res.statusCode != 200) {
      throw StreamSourceException('下载分段失败：HTTP ${res.statusCode}');
    }

    final dir = await Directory.systemTemp.createTemp('screenbridge_frame_');
    final file = File('${dir.path}${Platform.pathSeparator}segment.ts');
    await file.writeAsBytes(res.bodyBytes);

    return AdbBridge().decodeVideoFrame(file.path);
  }

  static Future<String> _get(String url) async {
    final res = await http
        .get(Uri.parse(url))
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) {
      throw StreamSourceException('读取播放列表失败：HTTP ${res.statusCode}');
    }
    return res.body;
  }
}
