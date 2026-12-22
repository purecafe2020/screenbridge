import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart';
import 'package:screenbridge_mobile/core/regional_presets.dart';
import 'package:screenbridge_mobile/core/stream_resolver.dart';
import 'package:screenbridge_mobile/core/web_share_resolver.dart';

void main() {
  group('地区预设第一批', () {
    test('港台新闻直播群为官方频道 live 入口', () {
      final news = regionalPresets
          .where((p) => p.region == '香港' || p.region == '台湾')
          .toList();
      expect(news.length, greaterThanOrEqualTo(5));
      for (final p in news) {
        expect(p.url, startsWith('https://www.youtube.com/@'));
        expect(p.url, endsWith('/live'));
        expect(p.needsRegionNetwork, isFalse);
      }
    });

    test('日韩平台入口标注地区网络，DRM 平台不进预设', () {
      final jp = regionalPresets.where((p) => p.region == '日本');
      expect(jp.map((p) => p.name),
          containsAll(['TVer', 'ABEMA', 'ニコニコ生放送']));
      expect(
          regionalPresets
              .firstWhere((p) => p.name == 'TVer')
              .needsRegionNetwork,
          isTrue);
      final kr = regionalPresets.where((p) => p.region == '韩国');
      expect(kr.map((p) => p.name), containsAll(['CHZZK', 'SOOP']));
      for (final p in regionalPresets) {
        expect(p.url, isNot(contains('netflix')));
        expect(p.url, isNot(contains('tving')));
        expect(p.url, isNot(contains('coupangplay')));
      }
    });

    test('分组保持清单顺序', () {
      expect(regionalPresetsByRegion().keys.toList(),
          ['香港', '台湾', '日本', '韩国']);
    });
  });

  group('CHZZK/SOOP 识别', () {
    test('平台判定与解析服务认领', () {
      expect(webSharePlatformFor('https://chzzk.naver.com/live/abc')?.id,
          'chzzk');
      expect(
          webSharePlatformFor('https://play.sooplive.co.kr/bj/123')?.id,
          'soop');
      expect(webSharePlatformFor('https://vod.afreecatv.com/player/1')?.id,
          'soop');
      expect(looksLikeSocialShare('https://chzzk.naver.com/video/1'),
          isTrue);
      expect(looksLikeSocialShare('https://www.sooplive.co.kr/'), isTrue);
      // 不误伤普通 naver 域名
      expect(webSharePlatformFor('https://www.naver.com/'), isNull);
    });

    test('直播判定区分点播', () {
      expect(isLiveSourceUrl('https://chzzk.naver.com/live/abc'), isTrue);
      expect(isLiveSourceUrl('https://chzzk.naver.com/video/123'), isFalse);
      expect(
          isLiveSourceUrl('https://play.sooplive.co.kr/bj/123'), isTrue);
      expect(isLiveSourceUrl('https://vod.sooplive.co.kr/player/1'),
          isFalse);
      expect(
          isLiveSourceUrl('https://abema.tv/now-on-air/abema-news'),
          isTrue);
      expect(isLiveSourceUrl('https://live.nicovideo.jp/watch/lv1'),
          isTrue);
    });
  });
}
