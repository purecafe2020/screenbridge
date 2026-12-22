import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart';
import 'package:screenbridge_mobile/core/regional_presets.dart';
import 'package:screenbridge_mobile/core/stream_resolver.dart';
import 'package:screenbridge_mobile/core/web_share_resolver.dart';

void main() {
  group('地区预设第一批', () {
    test('港台新闻直播群为官方频道 live 入口', () {
      final news = regionalPresets
          .where((p) =>
              (p.region == '香港' || p.region == '台湾') &&
              p.url.contains('youtube.com'))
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

    test('中天 handle 修正，TVB/RTHK 标注非 24 小时', () {
      final cti = regionalPresets.firstWhere((p) => p.name.contains('中天'));
      expect(cti.url, contains('ctinews'));
      expect(cti.url, isNot(contains('cti52')));
      for (final name in ['無綫新聞', 'RTHK']) {
        final p = regionalPresets
            .firstWhere((e) => e.name.contains(name) && e.url.contains('/live'));
        expect(p.note, contains('非 24 小时'));
      }
    });

    test('分组保持清单顺序', () {
      expect(regionalPresetsByRegion().keys.toList(),
          ['香港', '台湾', '日本', '韩国', '新加坡', '马来西亚', '泰国']);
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

  group('第2批现成解析', () {
    test('meWATCH/TrueID/LiTV 识别+后端优先+解析服务认领', () {
      expect(webSharePlatformFor('https://www.mewatch.sg/watch/1')?.id,
          'mewatch');
      expect(webSharePlatformFor('https://trueid.net/th-th/watch/1')?.id,
          'trueid');
      expect(webSharePlatformFor('https://www.litv.tv/vod/1')?.id, 'litv');
      for (final u in [
        'https://www.mewatch.sg/watch/1',
        'https://trueid.net/watch/1',
        'https://www.litv.tv/vod/1',
        'https://www.viu.com/ott/hk/zh-hk/vod/1',
        'https://www.iq.com/play/1',
        'https://wetv.vip/en/play/1',
      ]) {
        expect(webSharePlatformFor(u)?.preferBackend, isTrue, reason: u);
        expect(looksLikeSocialShare(u), isTrue, reason: u);
      }
    });

    test('直播判定只认明确 live 段', () {
      expect(isLiveSourceUrl('https://www.mewatch.sg/live/channel5'),
          isTrue);
      expect(isLiveSourceUrl('https://www.mewatch.sg/watch/1'), isFalse);
      expect(isLiveSourceUrl('https://trueid.net/live/1'), isTrue);
      expect(isLiveSourceUrl('https://www.litv.tv/vod/1'), isFalse);
    });

    test('新马泰预设分组齐全且标注地区网络', () {
      final sg = regionalPresets.where((p) => p.region == '新加坡');
      expect(sg.map((p) => p.name),
          containsAll(['meWATCH', 'iQIYI 国际版免费集']));
      expect(
          regionalPresets.firstWhere((p) => p.name == 'meWATCH')
              .needsRegionNetwork,
          isTrue);
      expect(regionalPresets.where((p) => p.region == '马来西亚'),
          isNotEmpty);
      final th = regionalPresets.where((p) => p.region == '泰国');
      expect(th.map((p) => p.name),
          containsAll(['WeTV 泰国免费集', 'TrueID 免费内容']));
    });
  });

  group('审核修复：引导/拆分/标注', () {
    test('首页类预设走引导，新闻直播直解析', () {
      for (final p in regionalPresets) {
        if (p.url.contains('youtube.com')) {
          expect(p.homepageGuide, isFalse, reason: p.name);
          expect(p.captureGuide, isFalse, reason: p.name);
        } else if (!p.captureGuide) {
          expect(p.homepageGuide, isTrue, reason: p.name);
        }
      }
    });

    test('双平台条目已拆分，各挂自己登录入口', () {
      for (final p in regionalPresets) {
        expect(p.name, isNot(contains(' / ')), reason: p.name);
      }
      final sg = regionalPresets.where((p) => p.region == '新加坡');
      expect(sg.map((p) => p.name),
          containsAll(['Viu 免费集', 'WeTV 免费集']));
      final my = regionalPresets.where((p) => p.region == '马来西亚');
      expect(my.map((p) => p.name),
          containsAll(['iQIYI 国际版免费集', 'Viu 免费集']));
    });

    test('部分限区平台统一标注需地区网络', () {
      for (final name in ['ニコニコ生放送', 'CHZZK', 'SOOP', 'WeTV 泰国免费集']) {
        expect(
            regionalPresets.firstWhere((p) => p.name == name)
                .needsRegionNetwork,
            isTrue,
            reason: name);
      }
    });
  });

  group('第3批公共台与抓屏指南', () {
    test('抓屏指南入口不冒充解析，DRM 平台不进预设', () {
      final guides = regionalPresets.where((p) => p.captureGuide).toList();
      expect(guides.map((p) => p.name),
          containsAll(['ViuTV 抓屏指南', 'HOY TV 抓屏指南', 'RTM Klik 指南']));
      for (final p in guides) {
        expect(p.needsRegionNetwork, isTrue, reason: p.name);
      }
      for (final p in regionalPresets) {
        for (final bad in ['netflix', 'disney', 'astro', 'singtel', 'mytvsuper']) {
          expect(p.url, isNot(contains(bad)), reason: p.name);
        }
      }
    });
  });
}
