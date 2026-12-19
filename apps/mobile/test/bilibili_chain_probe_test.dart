// Earstash 音频解析教训 1/3 落到 B站 durl/backup 链：
// 探整条候选链（主+backup 镜像）逐 host 诊断；全不可达
// 时丢游客指纹只重解析一次，仍失败如实报错（无签名 URL）。
import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/bilibili_resolver.dart';
import 'package:screenbridge_mobile/core/hls_recorder.dart';

void main() {
  BiliPlayStream seg(String url, List<String> backups) => BiliPlayStream([
        BiliSegment(order: 1, url: url, backupUrls: backups),
      ]);

  group('probeBiliCandidateChain', () {
    test('主镜像 403、backup 206：backup 顶到首位，逐 host 诊断无签名', () async {
      final probed = <String>[];
      final r = await probeBiliCandidateChain(
        const [
          'https://upos-sz-mirrorhw.bilivideo.com/a.mp4?sig=secret1',
          'https://upos-sz-mirrorakam.akamaized.net/a.mp4?sig=secret2',
          'https://upos-hz-mirror08c.bilivideo.com/a.mp4?sig=secret3',
        ],
        (u) async {
          probed.add(u);
          return u.contains('mirrorhw')
              ? 403
              : (u.contains('akamaized') ? 206 : 0);
        },
      );
      expect(probed.length, 3); // 整条链都探，不只主地址
      expect(r.anyReachable, isTrue);
      expect(r.ordered.first, contains('akamaized'));
      expect(r.ordered.last, contains('mirror08c'));
      expect(
          r.diagnostic,
          'upos-sz-mirrorhw.bilivideo.com=403,'
          'upos-sz-mirrorakam.akamaized.net=206,'
          'upos-hz-mirror08c.bilivideo.com=unreachable');
      expect(r.diagnostic, isNot(contains('secret')));
    });

    test('主可达不等慢 backup：立即收工，慢镜像记 timeout 保留备选', () async {
      final sw = Stopwatch()..start();
      final r = await probeBiliCandidateChain(
        const [
          'https://hw.example.com/a',
          'https://akam.example.com/a',
        ],
        (u) async {
          if (u.contains('akam')) {
            await Future<void>.delayed(const Duration(seconds: 5));
          }
          return 206;
        },
      );
      expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
      expect(r.ordered.first, contains('hw.example.com'));
      expect(r.diagnostic, contains('akam.example.com=timeout'));
    });

    test('主慢、backup 可达：deadline 收工不等主超时', () async {
      final sw = Stopwatch()..start();
      final r = await probeBiliCandidateChain(
        const [
          'https://akam.example.com/a',
          'https://hw.example.com/a',
        ],
        (u) async {
          if (u.contains('akam')) {
            await Future<void>.delayed(const Duration(seconds: 5));
          }
          return 206;
        },
        deadline: const Duration(milliseconds: 300),
      );
      expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
      expect(r.ordered.first, contains('hw.example.com'));
      expect(r.diagnostic, contains('akam.example.com=timeout'));
    });

    test('探针抛错按不可达记，不拖垮整链', () async {
      final r = await probeBiliCandidateChain(
        const ['https://a.example.com/x', 'https://b.example.com/x'],
        (u) async => u.contains('a.') ? throw Exception('boom') : 200,
      );
      expect(r.ordered.first, contains('b.example.com'));
      expect(r.diagnostic, contains('a.example.com=unreachable'));
    });
  });

  group('resolveBiliPlayStreamChain', () {
    test('主 403 backup 可达：不重置指纹、不重解析', () async {
      var fetches = 0;
      var resets = 0;
      final stream = await resolveBiliPlayStreamChain(
        fetch: () async {
          fetches++;
          return seg('https://hw.example.com/a?sig=s1',
              ['https://akam.example.com/a?sig=s2']);
        },
        probe: (u) async => u.contains('hw.') ? 403 : 206,
        resetGuest: () {
          resets++;
          return true;
        },
      );
      expect(fetches, 1);
      expect(resets, 0);
      expect(stream.firstUrl, contains('akam.example.com'));
      expect(
          stream.segments.single.backupUrls.single, contains('hw.example.com'));
      expect(stream.diagnostics, contains('hw.example.com=403'));
      expect(stream.diagnostics, isNot(contains('sig=')));
    });

    test('全候选 403：丢指纹只重解析一次，新镜像可达即成功', () async {
      var fetches = 0;
      var resets = 0;
      final stream = await resolveBiliPlayStreamChain(
        fetch: () async {
          fetches++;
          return fetches == 1
              ? seg('https://hw.example.com/a', ['https://hz.example.com/a'])
              : seg('https://akam.example.com/a', const []);
        },
        probe: (u) async => u.contains('akam.') ? 206 : 403,
        resetGuest: () {
          resets++;
          return true;
        },
      );
      expect(fetches, 2);
      expect(resets, 1);
      expect(stream.firstUrl, contains('akam.example.com'));
    });

    test('重解析后仍全不可达：如实抛错带 host/status，无签名', () async {
      var fetches = 0;
      await expectLater(
        resolveBiliPlayStreamChain(
          fetch: () async {
            fetches++;
            return seg('https://hw.example.com/a?sig=secret',
                ['https://hz.example.com/a?sig=secret']);
          },
          probe: (u) async => 403,
          resetGuest: () => true,
        ),
        throwsA(isA<StreamSourceException>()
            .having((e) => e.message, 'message', contains('hw.example.com=403'))
            .having((e) => e.message, 'message', isNot(contains('secret')))),
      );
      expect(fetches, 2); // 只重解析一次，不循环
    });

    test('指纹重置机会已用掉：不原样重解析，直接失败', () async {
      var fetches = 0;
      await expectLater(
        resolveBiliPlayStreamChain(
          fetch: () async {
            fetches++;
            return seg('https://hw.example.com/a', const []);
          },
          probe: (u) async => 403,
          resetGuest: () => false,
        ),
        throwsA(isA<StreamSourceException>()),
      );
      expect(fetches, 1);
    });

    test('多段任一段全不可达走重置；诊断汇总进 collect 结果', () async {
      final result = await collectBiliPartChannels(
        title: '长视频',
        pages: const [BiliPage(cid: 9, part: '正片')],
        fetch: (page) async => const BiliPlayStream(
          [
            BiliSegment(
                order: 1,
                url: 'https://akam.example.com/s1.mp4',
                backupUrls: ['https://hw.example.com/s1.mp4']),
          ],
          diagnostics: 'bili-chain hw.example.com=403,akam.example.com=206',
        ),
      );
      expect(result.diagnostics, contains('akam.example.com=206'));
      expect(
          result.channels.single.fallbackUrl, 'https://hw.example.com/s1.mp4');
    });
  });
}
