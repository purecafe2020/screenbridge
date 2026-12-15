import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/channel_features.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart';
import 'package:screenbridge_mobile/core/play_history.dart';

void main() {
  group('合流频道功能门控', () {
    const pair = StreamChannel(
      name: 'x · 1080p · 合流',
      url: 'https://e/v.mp4',
      audioUrl: 'https://e/a.m4a',
    );
    const muxed = StreamChannel(name: 'x', url: 'https://e/muxed.mp4');
    const hls = StreamChannel(name: 'live', url: 'https://e/live.m3u8');

    test('hasSeparateAudio 只认 audioUrl', () {
      expect(pair.hasSeparateAudio, isTrue);
      expect(muxed.hasSeparateAudio, isFalse);
      expect(hls.hasSeparateAudio, isFalse);
    });

    test('合流源录像/切片/转推如实拦下，下载走双轨合并不再拦', () {
      for (final f in [
        ChannelFeature.record,
        ChannelFeature.clip,
        ChannelFeature.relay,
      ]) {
        final reason = channelFeatureBlockReason(pair, f);
        expect(reason, isNotNull, reason: '$f 应被拦下');
        expect(reason, contains('合流'));
      }
      // 下载已接双轨合并管线（Pro 门控在 UI 入口），不拦截
      expect(channelFeatureBlockReason(pair, ChannelFeature.download),
          isNull);
    });

    test('普通源不受门控影响', () {
      for (final f in ChannelFeature.values) {
        expect(channelFeatureBlockReason(muxed, f), isNull);
        expect(channelFeatureBlockReason(hls, f), isNull);
      }
    });
  });

  group('PlayHistoryEntry 合流字段持久化兼容', () {
    test('旧记录（无 audioUrl 字段）正常加载', () {
      final e = PlayHistoryEntry.fromJson({
        'url': 'https://e/v.mp4',
        'name': '旧记录',
        'headers': {'Referer': 'https://e/'},
        'pos': 42,
        'dur': 600,
        'at': 1,
      });
      expect(e.audioUrl, '');
      expect(e.audioHeaders, isEmpty);
      expect(e.positionSec, 42);
    });

    test('合流记录往返保存声音轨', () {
      const e = PlayHistoryEntry(
        url: 'https://e/v.mp4',
        name: 'x · 合流',
        audioUrl: 'https://e/a.m4a',
        audioHeaders: {'Referer': 'https://e/'},
        positionSec: 42,
        durationSec: 600,
      );
      final back = PlayHistoryEntry.fromJson(e.toJson());
      expect(back.audioUrl, 'https://e/a.m4a');
      expect(back.audioHeaders['Referer'], 'https://e/');
    });

    test('普通记录不写空字段（旧版本可读）', () {
      const e = PlayHistoryEntry(url: 'https://e/m.mp4', name: 'x');
      expect(e.toJson().containsKey('audioUrl'), isFalse);
      expect(e.toJson().containsKey('audioHeaders'), isFalse);
    });
  });
}
