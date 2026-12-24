import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/platform_login.dart';
import 'package:screenbridge_mobile/core/self_host.dart';
import 'package:screenbridge_mobile/core/web_login_ua.dart';
import 'package:screenbridge_mobile/core/regional_presets.dart';
import 'package:screenbridge_mobile/core/web_share_resolver.dart';

void main() {
  group('平台登录规格', () {
    test('地区平台齐全且 id 与解析平台对齐', () {
      const expected = [
        'abema',
        'chzzk',
        'soop',
        'mewatch',
        'viu',
        'iqiyi-intl',
        'wetv',
        'trueid',
        'litv',
        'tver',
        'niconico',
      ];
      expect(platformLoginSpecs.map((s) => s.id), containsAll(expected));
      for (final spec in platformLoginSpecs) {
        // 解析侧必须认领同一 id，否则登录了也借不到会话重试。
        expect(webSharePlatforms.any((p) => p.id == spec.id), isTrue,
            reason: spec.id);
        expect(spec.loginUrl, startsWith('https://'), reason: spec.id);
        expect(spec.note, isNotEmpty, reason: spec.id);
      }
    });

    test('每平台注明自有账号登录方式（非 Google 路径）', () {
      const ownMethod = {
        'abema': 'ABEMA 邮箱/ID',
        'chzzk': 'Naver 账号',
        'soop': 'SOOP 自有 ID',
        'mewatch': 'meconnect 邮箱',
        'viu': 'Viu 邮箱/手机号',
        'iqiyi-intl': 'iQIYI 邮箱/手机号',
        'wetv': 'WeTV 邮箱/手机号',
        'trueid': 'TrueID 手机号/邮箱',
        'litv': 'LiTV 邮箱/手机号',
        'tver': 'TVer ID',
        'niconico': 'Niconico 邮箱/手机号',
      };
      for (final spec in platformLoginSpecs) {
        expect(spec.note, contains(ownMethod[spec.id]), reason: spec.id);
      }
      // Google 登录在 App 内被拦截，文案必须明确拦下误点。
      expect(googleLoginWarning, contains('不要用 Google 登录'));
      expect(googleLoginWarning, contains('平台自己的账号'));
    });

    test('未知平台无规格，不放假入口', () {
      expect(platformLoginSpecFor('netflix'), isNull);
      expect(platformLoginSpecFor(''), isNull);
    });
  });

  group('Android 登录页 UA（第三方 OAuth 同类问题）', () {
    test('共享 Firefox UA：无 Chrome/wv 标记', () {
      expect(androidWebLoginUa, contains('Firefox/'));
      expect(androidWebLoginUa, contains('Gecko/'));
      expect(androidWebLoginUa, isNot(contains('Chrome/')));
      expect(androidWebLoginUa.toLowerCase(), isNot(contains('wv)')));
    });

    test('取 Cookie 目标：X/Instagram 用 Firefox，国内保持移动 UA', () {
      final byName = {for (final t in cookieLoginTargets) t.name: t};
      expect(byName['X']?.userAgent, androidWebLoginUa);
      expect(byName['Instagram']?.userAgent, androidWebLoginUa);
      for (final name in ['抖音', 'Bilibili', '微博', '小红书']) {
        expect(byName[name]?.userAgent, cookieLoginMobileUa, reason: name);
      }
      // 保留清单锁定：自有账号登录的取 Cookie 目标齐全，
      // 不含 YouTube/Google（入口已撤除）。
      expect(byName.keys,
          containsAll(['抖音', 'Bilibili', '微博', '小红书', 'X', 'Instagram']));
      expect(byName.keys.any((n) => n.contains('YouTube')), isFalse);
    });
  });

  group('登录标记存取', () {
    test('解析只认 id=1，损坏内容一律未登录', () {
      expect(parsePlatformLoginFlags('abema=1\nviu=0\nbad\n=1\nchzzk=1'),
          {'abema': true, 'viu': false, 'chzzk': true});
      expect(parsePlatformLoginFlags(null), isEmpty);
      expect(parsePlatformLoginFlags(''), isEmpty);
      expect(parsePlatformLoginFlags('abema=yes'), {'abema': false});
    });

    test('编码只写已登录且可往返', () {
      final encoded =
          encodePlatformLoginFlags({'viu': true, 'abema': false, 'soop': true});
      expect(parsePlatformLoginFlags(encoded), {'soop': true, 'viu': true});
    });
  });

  group('预设挂接与引导文案', () {
    test('需登录平台预设都挂了登录入口，新闻/公共台不挂', () {
      final byName = {for (final p in regionalPresets) p.name: p};
      expect(byName['ABEMA']?.loginPlatformId, 'abema');
      expect(byName['CHZZK']?.loginPlatformId, 'chzzk');
      expect(byName['meWATCH']?.loginPlatformId, 'mewatch');
      expect(byName['TrueID 免费内容']?.loginPlatformId, 'trueid');
      expect(byName['無綫新聞 TVB News 直播']?.loginPlatformId, isNull);
      expect(byName['CNA 公开直播指南']?.loginPlatformId, isNull);
      for (final p in regionalPresets) {
        final id = p.loginPlatformId;
        if (id != null) {
          expect(platformLoginSpecFor(id), isNotNull, reason: p.name);
        }
      }
    });

    test('引导文案区分已登录/未登录', () {
      expect(platformLoginHint('ABEMA', loggedIn: false), contains('地球图标'));
      expect(platformLoginHint('ABEMA', loggedIn: true), contains('已登录'));
      expect(platformLoginHint('ABEMA', loggedIn: true), contains('不绕过'));
    });
  });
}
