import 'dart:io';

import 'package:flutter/services.dart';

/// 视频剪辑（v0.16，方案 A 无重编码）的 Dart 侧：范围数学（纯函数可测）
/// + 原生 MediaBridge 通道（Android: MediaExtractor/MediaMuxer 拷贝样本）。
///
/// 诚实边界：切点落在关键帧上，实际起点可能比所选时间早 1~2 秒；
/// TS 录像经同一通道转封装为 MP4；桌面端暂不支持（UI 层按平台隐藏入口）。

/// 剪辑范围：[startMs, endMs]，毫秒。endMs 为 null 表示直到结尾。
class TrimRange {
  const TrimRange(this.startMs, this.endMs);
  final int startMs;
  final int? endMs;

  int durationMs(int totalMs) => (endMs ?? totalMs) - startMs;
}

/// 把用户拖出的范围夹回合法区间：不越界、至少保留 [minKeepMs]。
TrimRange clampTrimRange({
  required int totalMs,
  required int startMs,
  required int? endMs,
  int minKeepMs = 1000,
}) {
  if (totalMs <= 0) return const TrimRange(0, null);
  var s = startMs.clamp(0, totalMs);
  int? e = endMs?.clamp(0, totalMs);
  if (e != null && e - s < minKeepMs) {
    // 优先保开始点，向后凑满最小时长；顶到结尾就反推开始点。
    e = s + minKeepMs;
    if (e > totalMs) {
      e = totalMs;
      s = totalMs - minKeepMs;
      if (s < 0) s = 0;
    }
  }
  if (e != null && e >= totalMs) e = null; // 选到结尾就按「直到结尾」存
  return TrimRange(s, e);
}

/// mm:ss / h:mm:ss 时间标签。
String formatClipTime(int ms) {
  if (ms < 0) ms = 0;
  final totalSec = ms ~/ 1000;
  final h = totalSec ~/ 3600;
  final m = (totalSec % 3600) ~/ 60;
  final s = totalSec % 60;
  final mm = h > 0 ? m.toString().padLeft(2, '0') : '$m';
  final ss = s.toString().padLeft(2, '0');
  return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
}

class VideoTrimmer {
  VideoTrimmer._();

  static const MethodChannel _channel = MethodChannel('io.screenbridge/media');

  /// 当前平台是否支持剪辑（仅 Android 原生桥）。
  static bool get isSupported => Platform.isAndroid;

  /// 执行剪辑，输出 MP4 到 [dstPath]，返回成品时长（毫秒）。
  /// 失败抛 [PlatformException]，message 为可读原因。
  static Future<int> trim({
    required String srcPath,
    required String dstPath,
    required TrimRange range,
  }) async {
    final res = await _channel.invokeMapMethod<String, dynamic>('trimVideo', {
      'src': srcPath,
      'dst': dstPath,
      'startMs': range.startMs,
      'endMs': range.endMs ?? -1,
    });
    return (res?['durationMs'] as num?)?.toInt() ?? range.durationMs(0);
  }
}
