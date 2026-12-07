import 'dart:io';

import 'package:http/http.dart' as http;

import 'adb_bridge.dart';
import 'hls_recorder.dart';
import '../core/l10n.dart';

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
      throw StreamSourceException(S.tr('这个流是 AES-128 加密的，截图暂不支持'));
    }
    final isTs = mediaText.contains('.ts') || mediaText.contains('.m2ts');
    if (!isTs) {
      throw StreamSourceException(S.tr('这个流不是 TS 分段，截图暂不支持'));
    }

    // 直播流是滑动窗口：越靠后的分段越新，最旧的那个常常已经过期（404）。
    // 从后往前试最后几个，避开刚生成、可能还没写完的尾部分段。
    final segments = <String>[];
    for (final raw in mediaText.split(RegExp(r'\r?\n'))) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      segments.add(resolveUrl(mediaUrl, line));
    }
    if (segments.isEmpty) {
      throw StreamSourceException(S.tr('播放列表里没有可截取的分段'));
    }

    final tail = segments.length > 3 ? segments.sublist(segments.length - 3) : segments;
    final candidates = tail.reversed.toList();
    Object? lastError;
    for (final segment in candidates) {
      try {
        final res = await http
            .get(Uri.parse(segment))
            .timeout(const Duration(seconds: 20));
        if (res.statusCode != 200) {
          lastError = StreamSourceException(S.tr('下载分段失败：HTTP {c}', {'c': '${res.statusCode}'}));
          continue;
        }
        final dir = await Directory.systemTemp.createTemp('screenbridge_frame_');
        final file = File('${dir.path}${Platform.pathSeparator}segment.ts');
        await file.writeAsBytes(res.bodyBytes);
        final decoded = await AdbBridge().decodeVideoFrame(file.path);
        if (decoded.isNotEmpty) return decoded;
        lastError = StreamSourceException(S.tr('这个分段解不出画面，试前一个'));
      } catch (e) {
        lastError = e; // 这个分段取不到，试前一个
      }
    }
    throw lastError is StreamSourceException
        ? lastError
        : StreamSourceException(S.tr('取画面失败：{e}', {'e': '$lastError'}));
  }

  static Future<String> _get(String url) async {
    final res = await http
        .get(Uri.parse(url))
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) {
      throw StreamSourceException(S.tr('读取播放列表失败：HTTP {c}', {'c': '${res.statusCode}'}));
    }
    return res.body;
  }
}
