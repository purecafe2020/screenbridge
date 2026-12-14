// UI 接线回归测试（2026-12-14 收尾）：
// 1. 录制/下载 partial 交付文案如实（完整不误报、部分说明缺失）
// 2. stall/partial 新文案英文不回退中文
// 3. probe variant 传参改变出口决策（UI 调用点传 variant 的依据）
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart';
import 'package:screenbridge_mobile/core/l10n.dart';
import 'package:screenbridge_mobile/core/playback_probe.dart';
import 'package:screenbridge_mobile/core/stream_player.dart';

void main() {
  tearDown(() => S.lang = 'zh');

  group('partial 交付文案', () {
    test('完整录制：说明为空，完成文案照常', () {
      const stats = StreamSegmentStats(segments: 10, bytes: 2048, isLive: true);
      expect(formatPartialDeliveryNote(stats), isEmpty);
      expect(formatRecordingDoneStatus(stats), contains('录制完成'));
      expect(formatRecordingDoneStatus(stats), isNot(contains('部分')));
    });

    test('部分交付：说清已交付段数/大小与缺失，不说录制完成', () {
      const stats = StreamSegmentStats(
        segments: 8,
        bytes: 1024 * 500,
        isLive: true,
        failedSegments: 2,
        discontinuities: 1,
        partial: true,
      );
      final note = formatPartialDeliveryNote(stats, diagnostic: '分段 9 超时');
      expect(note, contains('已交付部分文件'));
      expect(note, contains('8 段'));
      expect(note, contains('跳过 2 个失败分段'));
      expect(note, contains('源重启不连续 1 处'));
      expect(note, contains('分段 9 超时'));
      final status = formatRecordingDoneStatus(stats);
      expect(status, startsWith('录制部分完成'));
      expect(status, isNot(contains('录制完成，共')));
    });

    test('仅提前收尾（无跳段）也算 partial 并如实说明', () {
      const stats = StreamSegmentStats(
          segments: 3, bytes: 1024, isLive: true, partial: true);
      final note = formatPartialDeliveryNote(stats, diagnostic: '清单获取失败');
      expect(note, contains('内容不完整'));
      expect(note, contains('清单获取失败'));
      expect(note, isNot(contains('跳过')));
    });
  });

  group('新文案英文不回退中文', () {
    test('stall 重连/放弃文案英文', () {
      S.lang = 'en';
      final reopen = formatStallStatus(
        const StallDecision(StallActionKind.reopen,
            delay: Duration(seconds: 2),
            attempt: 1,
            reason: StallReason.positionStalled),
        maxAttempts: 5,
      );
      expect(reopen, contains('reconnecting'));
      expect(reopen, isNot(contains('重新连接')));
      final giveUp = formatStallStatus(
        const StallDecision(StallActionKind.giveUp,
            attempt: 5, reason: StallReason.streamEnded),
        maxAttempts: 5,
      );
      expect(giveUp, contains('did not recover'));
      expect(giveUp, isNot(contains('手动')));
    });

    test('partial 文案英文', () {
      S.lang = 'en';
      const stats = StreamSegmentStats(
          segments: 8,
          bytes: 2048,
          isLive: true,
          failedSegments: 2,
          partial: true);
      final status = formatRecordingDoneStatus(stats);
      expect(status, contains('partially complete'));
      expect(status, contains('Partial file delivered'));
      expect(status, isNot(contains('部分')));
    });
  });

  group('probe variant 出口决策', () {
    test('minimalHeaders 形态探针直连，normal 走代理', () async {
      final seen = <String?>[];
      http.Client factory(String? proxyUrl) {
        seen.add(proxyUrl);
        return MockClient(
            (req) async => http.Response('#EXTM3U\n#EXT-X-VERSION:3\n', 200));
      }

      Future<ProxyInfo?> detector() async =>
          const ProxyInfo('http://127.0.0.1:7890', 'registry');

      var r = await probePlaybackUrl('https://video.twimg.com/a.m3u8',
          variant: PlaybackVariant.minimalHeaders,
          proxyDetector: detector,
          clientFactory: factory);
      expect(r.proxyUsed, isFalse);
      expect(seen.last, isNull);

      r = await probePlaybackUrl('https://video.twimg.com/a.m3u8',
          variant: PlaybackVariant.normal,
          proxyDetector: detector,
          clientFactory: factory);
      expect(r.proxyUsed, isTrue);
      expect(seen.last, 'http://127.0.0.1:7890');
    });
  });
}
