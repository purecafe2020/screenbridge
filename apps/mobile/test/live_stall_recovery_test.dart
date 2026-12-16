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

  group('直播缓冲保护（20 秒缓冲带，边缓冲边播）', () {
    test('直播预读 20 秒、起播/回填 5 秒，hls-bitrate 不设上限', () {
      for (final step in [0, 1, 2]) {
        final live = livePlaybackProperties(isLive: true, qualityStep: step);
        expect(live['hls-bitrate'], 'max');
        expect(live['cache'], 'yes');
        expect(live['cache-secs'], '20');
        expect(live['demuxer-readahead-secs'], '20');
        expect(live['cache-pause'], 'yes');
        expect(live['cache-pause-initial'], 'yes');
        expect(live['cache-pause-wait'], '5');
      }
      expect(liveBufferTargetSecs, 20);
      expect(liveBufferFillSecs, 5);
    });
    test('点播写回 mpv 默认，不残留直播缓冲属性', () {
      final vod = livePlaybackProperties(isLive: false);
      expect(vod['cache-secs'], '10');
      expect(vod['demuxer-readahead-secs'], '1');
      expect(vod['cache-pause-initial'], 'no');
      expect(vod['cache-pause-wait'], '1');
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

  group('直播回归 2026-12-16 双开/旧清单', () {
    test('直播未出画错误不走修复阶梯，清单已死才重解析', () {
      expect(
          livePendingErrorAction(
              isLive: true, playbackStarted: false, streamDead: false),
          LivePendingErrorAction.waitWatchdog);
      expect(
          livePendingErrorAction(
              isLive: true, playbackStarted: false, streamDead: true),
          LivePendingErrorAction.reResolveNow);
      expect(
          livePendingErrorAction(
              isLive: true, playbackStarted: true, streamDead: true),
          LivePendingErrorAction.notLive);
      expect(
          livePendingErrorAction(
              isLive: false, playbackStarted: false, streamDead: true),
          LivePendingErrorAction.notLive);
    });
    test('同地址 3 秒内重复点选忽略，恢复重试不受限', () {
      expect(
          shouldIgnoreDuplicateSelect(
              url: 'https://x/live',
              lastUrl: 'https://x/live',
              sinceLastSelect: const Duration(seconds: 1),
              keepRecovery: false),
          isTrue);
      expect(
          shouldIgnoreDuplicateSelect(
              url: 'https://x/live',
              lastUrl: 'https://x/live',
              sinceLastSelect: const Duration(seconds: 1),
              keepRecovery: true),
          isFalse);
      expect(
          shouldIgnoreDuplicateSelect(
              url: 'https://x/live',
              lastUrl: 'https://x/live',
              sinceLastSelect: const Duration(seconds: 5),
              keepRecovery: false),
          isFalse);
      expect(
          shouldIgnoreDuplicateSelect(
              url: 'https://x/other',
              lastUrl: 'https://x/live',
              sinceLastSelect: const Duration(seconds: 1),
              keepRecovery: false),
          isFalse);
    });
    test('直播看门狗先重解析新清单，再后端/放弃', () {
      PlaybackFallbackStage? next(PlaybackFallbackStage stage,
              {bool backend = true}) =>
          watchdogNextStage(
              stage: stage,
              elapsed: const Duration(seconds: 26),
              positionAdvanced: false,
              canLowerQuality: false,
              backendConfigured: backend,
              isLive: true,
              liveReResolveAvailable: true);
      expect(next(PlaybackFallbackStage.primary),
          PlaybackFallbackStage.liveReResolve);
      expect(next(PlaybackFallbackStage.liveReResolve),
          PlaybackFallbackStage.backend);
      expect(next(PlaybackFallbackStage.liveReResolve, backend: false),
          PlaybackFallbackStage.giveUp);
    });

    test('直播缓冲填满中看门狗不误杀：25 秒超时、高水位延到 45 秒', () {
      PlaybackFallbackStage? at(int sec,
              {Duration buffered = Duration.zero, double pct = 0}) =>
          watchdogNextStage(
              stage: PlaybackFallbackStage.primary,
              elapsed: Duration(seconds: sec),
              positionAdvanced: false,
              canLowerQuality: false,
              backendConfigured: true,
              isLive: true,
              liveReResolveAvailable: true,
              buffered: buffered,
              bufferingPct: pct);
      // 真机形态：10 秒、缓冲 4.7 秒/92% 正在填 cache-pause
      expect(
          at(10, buffered: const Duration(milliseconds: 4733), pct: 92),
          isNull);
      expect(at(24), isNull);
      expect(at(26), PlaybackFallbackStage.liveReResolve);
      expect(at(44, pct: 92), isNull);
      expect(at(46, pct: 92), PlaybackFallbackStage.liveReResolve);
      // 点播不受影响：10 秒照常回退
      expect(
          watchdogNextStage(
              stage: PlaybackFallbackStage.primary,
              elapsed: const Duration(seconds: 11),
              positionAdvanced: false,
              canLowerQuality: true,
              backendConfigured: true),
          PlaybackFallbackStage.lowerQuality);
    });
  });
}
