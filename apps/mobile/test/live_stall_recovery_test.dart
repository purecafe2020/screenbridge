import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart';
import 'package:screenbridge_mobile/core/stream_player.dart';

void main() {
  group('直播直链推断（旧快照无 isLive 标记）', () {
    test('YouTube 直播清单判直播，点播 googlevideo 不误判', () {
      const live =
          'https://manifest.googlevideo.com/api/manifest/hls_variant/x/playlist/index.m3u8';
      expect(isLiveStreamUrl(live), isTrue);
      expect(isLivePlaybackUrl(live), isTrue);
      const ch = StreamChannel(name: 'live', url: live);
      expect(ch.effectiveIsLive, isTrue);
      const vod = 'https://rr4---sn-x.googlevideo.com/videoplayback?id=1';
      expect(isLiveStreamUrl(vod), isFalse);
      expect(isLivePlaybackUrl(vod), isFalse);
    });
  });

  group('直播质量上限自适应', () {
    test('首播 720p 档，卡顿逐档降', () {
      expect(liveQualityCapBps(0), 3000000);
      expect(liveQualityCapBps(1), 1500000);
      expect(liveQualityCapBps(2), 800000);
      expect(liveQualityCapBps(5), 800000);
    });
    test('直播属性限码率+小缓存，点播恢复默认', () {
      final live = livePlaybackProperties(isLive: true, qualityStep: 1);
      expect(live['hls-bitrate'], '1500000');
      expect(live['cache-pause'], 'no');
      final vod = livePlaybackProperties(isLive: false);
      expect(vod['hls-bitrate'], 'max');
      expect(vod['cache-pause'], 'yes');
    });
  });

  group('直播断流看门狗重开（不 seek 旧位置）', () {
    test('已出画后 tcp 断流触发重开，退避封顶', () {
      final wd = StallWatchdog();
      StallSample sample(Duration now, Duration pos,
              {String? error, bool playing = true}) =>
          StallSample(
              now: now,
              position: pos,
              playing: playing,
              buffering: false,
              isLive: true,
              error: error);
      // 基线 + 推进 = 已出画（DVR 窗口位置 14s 形态）
      wd.onSample(sample(Duration.zero, const Duration(seconds: 10)));
      wd.onSample(
          sample(const Duration(seconds: 1), const Duration(seconds: 14)));
      final d = wd.onSample(sample(
          const Duration(seconds: 47), const Duration(seconds: 14),
          error: 'tcp: ffurl_read returned 0xffffff76', playing: false));
      expect(d.kind, StallActionKind.reopen);
      expect(d.attempt, 1);
    });
  });
}
