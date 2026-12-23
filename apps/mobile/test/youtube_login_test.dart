import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/app_data.dart';
import 'package:screenbridge_mobile/core/youtube_login_state.dart';
import 'package:screenbridge_mobile/core/web_login_ua.dart';
import 'package:screenbridge_mobile/core/youtube_resolver.dart';

/// YouTube 自有账号登录解析（2026-12-21）：游客优先不变，
/// 游客被机器人检查/要求登录且本机开关开启时才借 WebView
/// 登录会话重试。纯函数与 flag 持久化在此锁定；真实账号
/// 登录与页面内 fetch 只能在用户设备上验收。
void main() {
  group('shouldTryYoutubeAuth', () {
    test('开关开启 + 机器人检查 -> 重试', () {
      expect(shouldTryYoutubeAuth([YoutubeFailureKind.botCheck], true), isTrue);
    });

    test('开关开启 + 要求登录 -> 重试', () {
      expect(
          shouldTryYoutubeAuth(
              [YoutubeFailureKind.other, YoutubeFailureKind.loginRequired],
              true),
          isTrue);
    });

    test('开关关闭 -> 永不重试', () {
      expect(
          shouldTryYoutubeAuth([YoutubeFailureKind.botCheck], false), isFalse);
      expect(shouldTryYoutubeAuth([YoutubeFailureKind.loginRequired], false),
          isFalse);
    });

    test('真权限/无合成流/其他失败 -> 不借登录态', () {
      for (final kind in [
        YoutubeFailureKind.unavailable,
        YoutubeFailureKind.noMuxed,
        YoutubeFailureKind.other,
        null,
      ]) {
        expect(shouldTryYoutubeAuth([kind], true), isFalse, reason: '$kind');
      }
      expect(shouldTryYoutubeAuth(const [], true), isFalse);
    });
  });

  group('youtubeAuthProfiles', () {
    test('顺序 TVHTML5 -> MWEB -> VISIONOS，复用游客配置', () {
      final profiles = youtubeAuthProfiles();
      expect(profiles.map((p) => p.clientName).toList(),
          ['TVHTML5', 'MWEB', 'VISIONOS']);
      for (final p in profiles) {
        final guest = youtubeClientProfiles
            .firstWhere((g) => g.clientName == p.clientName);
        expect(p.clientId, guest.clientId);
        expect(p.clientVersion, guest.clientVersion);
        expect(p.userAgent, guest.userAgent);
      }
    });
  });

  group('buildYoutubeAuthJs', () {
    final js = buildYoutubeAuthJs('dQw4w9WgXcQ');

    test('页面内带登录会话 POST player 接口', () {
      expect(js, contains('/youtubei/v1/player?prettyPrint=false'));
      expect(js, contains("credentials:'include'"));
      expect(js, contains("method:'POST'"));
      expect(js, contains('X-Youtube-Client-Name'));
      expect(js, contains('X-Youtube-Client-Version'));
      expect(js, contains('X-Goog-AuthUser'));
    });

    test('SAPISIDHASH 只在页面内计算', () {
      expect(js, contains('SAPISIDHASH'));
      expect(js, contains('__Secure-3PAPISID'));
      expect(js, contains('crypto.subtle'));
      expect(js, contains("digest('SHA-1'"));
      expect(js, contains('https://www.youtube.com'));
      // Cookie 值绝不回传 Dart：回传只拼 out 数组，
      // 不出现把 document.cookie 本身 return 出去的写法。
      expect(js, isNot(contains('return document.cookie')));
      expect(js, contains('return JSON.stringify({loggedIn:loggedIn,out:out})'));
      // 页面登录态回传：明确未登录时 Dart 侧清失效标记。
      expect(js, contains("ytcfg.get('LOGGED_IN')"));
      expect(js, contains('loggedIn===false'));
    });

    test('三家客户端按序内嵌，请求体带视频 ID 与客户端名', () {
      final tv = js.indexOf('"TVHTML5"');
      final mweb = js.indexOf('"MWEB"');
      final vision = js.indexOf('"VISIONOS"');
      expect(tv, greaterThanOrEqualTo(0));
      expect(mweb, greaterThan(tv));
      expect(vision, greaterThan(mweb));
      expect(js, contains('"videoId":"dQw4w9WgXcQ"'));
      expect(js, contains('"clientName":"TVHTML5"'));
      // 登录会话不需要游客 visitorData
      expect(js, isNot(contains('visitorData')));
    });

    test('内嵌 attempts 是合法 JSON 且形状与游客请求一致', () {
      final start = js.indexOf('var attempts=') + 'var attempts='.length;
      final end = js.indexOf(';\nfunction cookieVal');
      final attempts = jsonDecode(js.substring(start, end)) as List;
      expect(attempts.length, 3);
      final first = attempts.first as Map;
      expect(first['client'], 'TVHTML5');
      expect(first['clientId'], '7');
      final body = first['body'] as Map;
      expect(body['videoId'], 'dQw4w9WgXcQ');
      expect((body['context'] as Map)['client']['clientName'], 'TVHTML5');
    });
  });

  group('parseYoutubeAuthResults', () {
    test('逐客户端回传可解析', () {
      final text = jsonEncode([
        {'client': 'TVHTML5', 'http': 200, 'body': '{"a":1}'},
        {'client': 'MWEB', 'http': 0, 'body': '', 'error': 'x'},
      ]);
      final results = parseYoutubeAuthResults(text);
      expect(results.length, 2);
      expect(results.first.client, 'TVHTML5');
      expect(results.first.body, '{"a":1}');
    });

    test('畸形回传返回空列表不抛错', () {
      expect(parseYoutubeAuthResults(''), isEmpty);
      expect(parseYoutubeAuthResults('not json'), isEmpty);
      expect(parseYoutubeAuthResults('{"client":"TVHTML5"}'), isEmpty);
      expect(parseYoutubeAuthResults('[1,{"client":2}]'), isEmpty);
    });

    test('新形态 {loggedIn,out} 可解析，旧裸数组兼容', () {
      final text = jsonEncode({
        'loggedIn': true,
        'out': [
          {'client': 'MWEB', 'http': 200, 'body': '{}'},
        ],
      });
      expect(parseYoutubeAuthResults(text).single.client, 'MWEB');
      expect(parseYoutubeAuthLoggedIn(text), isTrue);
      expect(parseYoutubeAuthLoggedIn('{"loggedIn":false,"out":[]}'), isFalse);
      // 取不到登录态不清标记：null/畸形/旧形态一律 null。
      expect(parseYoutubeAuthLoggedIn('{"loggedIn":null,"out":[]}'), isNull);
      expect(parseYoutubeAuthLoggedIn('[]'), isNull);
      expect(parseYoutubeAuthLoggedIn('not json'), isNull);
    });
  });

  group('登录解析 flag', () {
    test('纯函数编解码：只有 1 算开启', () {
      expect(parseYoutubeLoginFlag('1'), isTrue);
      expect(parseYoutubeLoginFlag(' 1\n'), isTrue);
      expect(parseYoutubeLoginFlag('0'), isFalse);
      expect(parseYoutubeLoginFlag(''), isFalse);
      expect(parseYoutubeLoginFlag(null), isFalse);
      expect(parseYoutubeLoginFlag('true'), isFalse);
      expect(encodeYoutubeLoginFlag(true), '1');
      expect(encodeYoutubeLoginFlag(false), '0');
    });

    test('落盘持久化：写后清缓存重读一致，停用同样落盘', () async {
      final tmp = await Directory.systemTemp.createTemp('sb_yt_login_test_');
      addTearDown(() async {
        AppData.resetForTest();
        YoutubeLoginState.debugResetCache();
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });
      AppData.resetForTest(
        isWindows: false,
        documentsProvider: () async => tmp,
      );
      YoutubeLoginState.debugResetCache();
      expect(await YoutubeLoginState.isEnabled(), isFalse);

      await YoutubeLoginState.setEnabled(true);
      YoutubeLoginState.debugResetCache();
      expect(await YoutubeLoginState.isEnabled(), isTrue);
      final f = File(
          '${tmp.path}${Platform.pathSeparator}${YoutubeLoginState.fileName}');
      expect(f.readAsStringSync(), '1');

      await YoutubeLoginState.setEnabled(false);
      YoutubeLoginState.debugResetCache();
      expect(await YoutubeLoginState.isEnabled(), isFalse);
      expect(f.readAsStringSync(), '0');
    });
  });

  group('登录页常量', () {
    test('官方首页 + 桌面 Chrome UA（非 WebView UA）', () {
      expect(youtubeHomeUrl, 'https://www.youtube.com/');
      expect(youtubeDesktopUa, contains('Windows NT 10.0'));
      expect(youtubeDesktopUa, contains('Chrome/'));
      expect(youtubeDesktopUa.toLowerCase(), isNot(contains('wv)')));
      expect(youtubeDesktopUa, isNot(contains('Mobile')));
      // Android 登录页 Firefox UA（桌面 Chrome UA 实测被
      // Google 拦）：无 wv 标记、无 Chrome 字样。
      expect(youtubeAndroidLoginUa, contains('Firefox/'));
      expect(youtubeAndroidLoginUa, contains('Gecko/'));
      expect(youtubeAndroidLoginUa, isNot(contains('Chrome/')));
      expect(youtubeAndroidLoginUa.toLowerCase(), isNot(contains('wv)')));
      // 与全平台共享同一 Firefox 登录 UA，不各写一份漂移。
      expect(youtubeAndroidLoginUa, androidWebLoginUa);
    });
  });
}
