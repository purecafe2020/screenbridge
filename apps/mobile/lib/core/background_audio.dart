import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:path_provider/path_provider.dart';

/// 熄屏/后台播放（v0.17）：系统媒体会话 + 前台服务通知。
///
/// 架构：播放器本体仍在源流页（media_kit），本文件只做「系统侧」的桥——
/// 通知栏/锁屏/耳机按键通过回调指挥页面，页面把播放状态推回这里
/// 更新通知。两者解耦，页面销毁时注销回调，通知随之停止。
///
/// 权益：熄屏播放是 Pro 功能（License.canBackgroundPlay）；免费版
/// 切后台自动暂停，页面层负责拦截与引导，本文件不做权益判断。

/// 熄屏播放开关偏好（默认开；Pro 用户可在设置里关）。
class BgPlayPrefs {
  static bool enabled = true;

  static Future<File> _file() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}${Platform.pathSeparator}.sb_bgplay');
  }

  static Future<void> load() async {
    try {
      final f = await _file();
      if (await f.exists()) {
        enabled = (await f.readAsString()).trim() != '0';
      }
    } catch (_) {
      enabled = true;
    }
  }

  static Future<void> save(bool value) async {
    enabled = value;
    try {
      await (await _file()).writeAsString(value ? '1' : '0');
    } catch (_) {}
  }
}

/// 媒体会话处理器：通知栏/锁屏/耳机按键的落点。
class ScreenBridgeAudioHandler extends BaseAudioHandler {
  // 页面注册的指挥回调（页面销毁时置空）
  Future<void> Function()? onPlay;
  Future<void> Function()? onPause;
  Future<void> Function(int delta)? onSkipChannel;
  Future<void> Function(Duration position)? onSeek;
  void Function(bool duck)? onDuck;

  bool _playing = false;
  bool get isPlaying => _playing;

  /// 页面推送当前频道信息到通知（标题/封面/时长；直播无时长）。
  void updateItem({
    required String title,
    String? artUrl,
    Duration? duration,
  }) {
    mediaItem.add(MediaItem(
      id: title,
      title: title,
      album: 'ScreenBridge',
      duration: duration,
      artUri: (artUrl != null && artUrl.startsWith('http'))
          ? Uri.tryParse(artUrl)
          : null,
    ));
  }

  /// 页面推送播放状态到通知（播放/暂停图标、进度、倍速）。
  void updateState({
    required bool playing,
    required Duration position,
    bool buffering = false,
    double speed = 1.0,
  }) {
    _playing = playing;
    playbackState.add(PlaybackState(
      controls: [
        MediaControl.skipToPrevious,
        if (playing) MediaControl.pause else MediaControl.play,
        MediaControl.skipToNext,
        MediaControl.stop,
      ],
      systemActions: const {
        MediaAction.seek,
        MediaAction.seekForward,
        MediaAction.seekBackward,
      },
      androidCompactActionIndices: const [0, 1, 2],
      processingState: buffering
          ? AudioProcessingState.buffering
          : AudioProcessingState.ready,
      playing: playing,
      updatePosition: position,
      speed: speed,
    ));
  }

  /// 停止通知与前台服务（页面销毁/用户点停止时）。
  Future<void> shutdown() async {
    _playing = false;
    playbackState.add(PlaybackState(
      processingState: AudioProcessingState.idle,
      playing: false,
    ));
    await super.stop();
  }

  @override
  Future<void> play() async => onPlay?.call();

  @override
  Future<void> pause() async => onPause?.call();

  @override
  Future<void> stop() async {
    await onPause?.call();
    await shutdown();
  }

  @override
  Future<void> skipToNext() async => onSkipChannel?.call(1);

  @override
  Future<void> skipToPrevious() async => onSkipChannel?.call(-1);

  @override
  Future<void> seek(Duration position) async => onSeek?.call(position);
}

/// 全局处理器（main 初始化后赋值；非 Android 为 null）。
ScreenBridgeAudioHandler? bgAudioHandler;

/// 初始化后台播放（仅 Android；其他平台桌面本就能后台播）。
/// 同时接音频焦点：来电/其他 App 出声时暂停或压低，耳机拔出暂停。
Future<void> initBackgroundAudio() async {
  if (!Platform.isAndroid) return;
  final session = await AudioSession.instance;
  await session.configure(const AudioSessionConfiguration.music());

  bgAudioHandler = await AudioService.init(
    builder: () => ScreenBridgeAudioHandler(),
    config: const AudioServiceConfig(
      androidNotificationChannelId: 'io.screenbridge.playback',
      androidNotificationChannelName: 'ScreenBridge 播放',
      androidNotificationOngoing: false,
      // 暂停时保留通知（可从通知继续播）；点停止才移除
      androidStopForegroundOnPause: false,
    ),
  );

  // 音频焦点中断：begin 时暂停（duck 型压低音量），end 时恢复
  var interruptedWhilePlaying = false;
  session.interruptionEventStream.listen((event) {
    final handler = bgAudioHandler;
    if (handler == null) return;
    if (event.begin) {
      switch (event.type) {
        case AudioInterruptionType.duck:
          handler.onDuck?.call(true);
        case AudioInterruptionType.pause:
        case AudioInterruptionType.unknown:
          interruptedWhilePlaying = handler.isPlaying;
          if (interruptedWhilePlaying) handler.onPause?.call();
      }
    } else {
      switch (event.type) {
        case AudioInterruptionType.duck:
          handler.onDuck?.call(false);
        case AudioInterruptionType.pause:
          if (interruptedWhilePlaying) handler.onPlay?.call();
          interruptedWhilePlaying = false;
        case AudioInterruptionType.unknown:
          interruptedWhilePlaying = false;
      }
    }
  });

  // 耳机拔出/蓝牙断开：自动暂停，避免外放惊吓
  session.becomingNoisyEventStream.listen((_) {
    final handler = bgAudioHandler;
    if (handler != null && handler.isPlaying) {
      handler.onPause?.call();
    }
  });
}
