import 'dart:async';
import 'dart:typed_data';

import 'package:media_kit/media_kit.dart';

/// 封装 media_kit 播放器：真正播放 HLS/IPTV 流，并从当前播放画面截图。
///
/// 为什么不用原来的 TS 分段取帧：那是 hack，直播流分段滑动、常取不到。
/// 播放器把画面真正解出来，screenshot() 抓的就是用户眼前看到的这一帧。
///
/// 播放器化（2026-12-11）：对外暴露位置/时长/缓冲/播放状态流与
/// seek、倍速，UI 层据此做全屏、进度条、频道切换等完整播放器操作。
class StreamPlayer {
  late final Player player;

  StreamPlayer() {
    player = Player(
      configuration: const PlayerConfiguration(
        // HLS 直播不需要从头缓存，降低首帧延迟
        bufferSize: 16 * 1024 * 1024,
      ),
    );
  }

  /// 打开代次：快速切频道时让旧的合流音轨挂载流程自动作废，
  /// 避免把上一条的声音轨挂到新画面上。
  int _openGen = 0;

  /// 打开一个流地址并开始播放。master playlist 由 libmpv 自己选码率。
  /// [headers] 透传给 libmpv（如 B 站 CDN 要求的 Referer 防盗链头）。
  ///
  /// 真合流：[audioUrl] 非空时 [url] 是纯画面流，打开后以 libmpv
  /// 外挂音轨（audio-add）挂上独立声音流同播，seek/倍速/熄屏由
  /// libmpv 统一同步。[audioHeaders] 与 [headers] 合并透传
  /// （libmpv 的 http-header-fields 是播放器级属性，音轨共用）。
  /// 返回声音轨是否挂载成功：无需合流时恒 true；挂载失败返回
  /// false，UI 必须如实提示，不能静默无声播放。
  Future<bool> open(
    String url, {
    Map<String, String>? headers,
    String audioUrl = '',
    Map<String, String>? audioHeaders,
  }) async {
    final gen = ++_openGen;
    final merged = <String, String>{
      ...?headers,
      ...?audioHeaders,
    };
    await player.open(Media(url, httpHeaders: merged.isEmpty ? null : merged));
    if (audioUrl.isEmpty) return true;
    return _attachExternalAudio(audioUrl, gen);
  }

  /// 等画面文件加载出轨信息后再 audio-add（文件未加载时 mpv 会
  /// 拒绝外挂音轨），并以 mpv 实际轨列表验证挂载成功——
  /// media_kit 的选中状态是乐观更新，不能当成功依据。
  /// 纯画面流本身没有音频轨，轨列表出现音频轨即挂载成功。
  Future<bool> _attachExternalAudio(String audioUrl, int gen) async {
    bool audioPresent() => player.state.tracks.audio.isNotEmpty;
    // 等文件加载（出现轨信息或时长）；超时也继续尝试挂载一次
    final loadDeadline = DateTime.now().add(const Duration(seconds: 10));
    while (DateTime.now().isBefore(loadDeadline)) {
      if (gen != _openGen) return false;
      if (player.state.tracks.video.isNotEmpty ||
          player.state.duration > Duration.zero) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    for (var attempt = 0; attempt < 2; attempt++) {
      if (gen != _openGen) return false;
      try {
        await player.setAudioTrack(
          AudioTrack.uri(audioUrl, title: 'external-audio'),
        );
      } catch (_) {
        // mpv 拒绝时下面轨列表验证会判失败，走重试/如实返回
      }
      final deadline = DateTime.now().add(const Duration(seconds: 4));
      while (DateTime.now().isBefore(deadline)) {
        if (gen != _openGen) return false;
        if (audioPresent()) return true;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    return audioPresent();
  }

  Future<void> play() => player.play();
  Future<void> pause() => player.pause();

  /// 跳到指定位置（点播）；直播流调用无效，UI 层应隐藏进度条。
  Future<void> seek(Duration position) => player.seek(position);

  /// 播放倍速（0.5 / 1.0 / 1.25 / 1.5 / 2.0 等）。
  Future<void> setRate(double rate) => player.setRate(rate);

  /// 音量 0–100（音频焦点压低时用）。
  Future<void> setVolume(double volume) => player.setVolume(volume);

  /// 熄屏播放时关视频轨只解音频（省电）；回前台恢复自动选轨。
  Future<void> setVideoEnabled(bool enabled) => player.setVideoTrack(
        enabled ? VideoTrack.auto() : VideoTrack.no(),
      );

  // —— 状态流：UI 的唯一真相来源，避免手写状态与播放器脱节 ——
  Stream<bool> get playingStream => player.stream.playing;
  Stream<Duration> get positionStream => player.stream.position;
  Stream<Duration> get durationStream => player.stream.duration;
  Stream<bool> get bufferingStream => player.stream.buffering;

  /// 点播播完事件（连播下一频道用）。
  Stream<bool> get completedStream => player.stream.completed;

  Duration get position => player.state.position;
  Duration get duration => player.state.duration;

  /// 从当前播放画面截一帧，返回 JPEG 字节；播放未就绪时返回 null。
  Future<Uint8List?> screenshot() => player.screenshot();

  void dispose() => player.dispose();
}

/// 是否直播：libmpv 对直播 HLS 通常报时长 0（或未知），
/// 此时没有可拖的进度条，UI 显示「直播中」。
bool isLiveDuration(Duration duration) => duration <= Duration.zero;

/// 频道切换的下标计算：delta 为 +1/-1，首尾循环。
/// count<=0 或 current 不在范围内时返回 -1（不切换）。
int nextChannelIndex(int current, int count, int delta) {
  if (count <= 0 || current < 0 || current >= count) return -1;
  return (current + delta) % count;
}

/// 播放时间格式化：m:ss，超过一小时为 h:mm:ss。
String formatPlaybackTime(Duration d) {
  if (d.isNegative) d = Duration.zero;
  final h = d.inHours;
  final m = d.inMinutes % 60;
  final s = d.inSeconds % 60;
  final ss = s.toString().padLeft(2, '0');
  if (h > 0) return '$h:${m.toString().padLeft(2, '0')}:$ss';
  return '$m:$ss';
}
