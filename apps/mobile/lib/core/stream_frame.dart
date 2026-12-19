import 'dart:io';

import 'package:http/http.dart' as http;

import 'adb_bridge.dart';
import 'app_data.dart';
import 'hls_playlist.dart';
import 'hls_recorder.dart';
import '../core/l10n.dart';

/// 从 HLS 源流取一帧截图。
///
/// 思路：下载播放列表里最近的一个 TS 分段到本地（AES-128 加密的先解密），
/// 再交给 Android 的 MediaMetadataRetriever 解码出画面。
/// 不引入 ffmpeg，APK 不增大。fMP4 分段暂不支持取帧（解码器对单分段
/// m4s 的支持不可靠），如实报错。
class StreamFrameGrabber {
  static Future<String> capture(String playlistUrl) async {
    final text = await _get(playlistUrl);

    var mediaUrl = playlistUrl;
    var mediaText = text;
    if (text.contains('#EXT-X-STREAM-INF')) {
      mediaUrl = pickBestVariant(text, playlistUrl);
      mediaText = await _get(mediaUrl);
    }

    final playlist = parseMediaPlaylist(mediaText, mediaUrl);
    if (playlist.isFmp4) {
      throw StreamSourceException(S.tr('这个流是 fMP4 分段，截图暂不支持（录制已支持）'));
    }
    if (playlist.segments.isEmpty) {
      throw StreamSourceException(S.tr('播放列表里没有可截取的分段'));
    }

    // 直播流是滑动窗口：越靠后的分段越新，最旧的那个常常已经过期（404）。
    // 从后往前试最后几个，避开刚生成、可能还没写完的尾部分段。
    final all = playlist.segments;
    final tail = all.length > 3 ? all.sublist(all.length - 3) : all;
    final candidates = tail.reversed.toList();
    Object? lastError;
    for (final segment in candidates) {
      try {
        final res = await http
            .get(Uri.parse(segment.url))
            .timeout(const Duration(seconds: 20));
        if (res.statusCode != 200) {
          lastError = StreamSourceException(S.tr('下载分段失败：HTTP {c}', {'c': '${res.statusCode}'}));
          continue;
        }
        var bytes = res.bodyBytes;
        final key = segment.key;
        if (key != null && key.method != 'NONE') {
          if (!key.isAes128 || key.uri == null) {
            throw StreamSourceException(
                S.tr('这个流用的是 {m} 加密，截图只支持 AES-128', {'m': key.method}));
          }
          final keyRes = await http
              .get(Uri.parse(key.uri!))
              .timeout(const Duration(seconds: 15));
          if (keyRes.statusCode != 200) {
            throw StreamSourceException(
                S.tr('获取密钥失败：HTTP {c}', {'c': '${keyRes.statusCode}'}));
          }
          bytes = await decryptAes128Segment(
              bytes, keyRes.bodyBytes, key, segment.sequence);
        }
        final dir = await AppData.createTemp('screenbridge_frame_');
        final file = File('${dir.path}${Platform.pathSeparator}segment.ts');
        await file.writeAsBytes(bytes);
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
