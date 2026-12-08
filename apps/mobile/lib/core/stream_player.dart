import 'dart:typed_data';

import 'package:media_kit/media_kit.dart';

/// 封装 media_kit 播放器：真正播放 HLS/IPTV 流，并从当前播放画面截图。
///
/// 为什么不用原来的 TS 分段取帧：那是 hack，直播流分段滑动、常取不到。
/// 播放器把画面真正解出来，screenshot() 抓的就是用户眼前看到的这一帧。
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

  /// 打开一个流地址并开始播放。master playlist 由 libmpv 自己选码率。
  /// [headers] 透传给 libmpv（如 B 站 CDN 要求的 Referer 防盗链头）。
  Future<void> open(String url, {Map<String, String>? headers}) =>
      player.open(Media(url, httpHeaders: headers));

  Future<void> play() => player.play();
  Future<void> pause() => player.pause();

  /// 从当前播放画面截一帧，返回 JPEG 字节；播放未就绪时返回 null。
  Future<Uint8List?> screenshot() => player.screenshot();

  void dispose() => player.dispose();
}
