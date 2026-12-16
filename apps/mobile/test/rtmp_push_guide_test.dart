import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/l10n.dart';
import 'package:screenbridge_mobile/core/rtmp.dart';
import 'package:screenbridge_mobile/core/rtmp_push_guide.dart';

void main() {
  group('推流指南条目', () {
    test('六个常用平台齐全，步骤与示例非空', () {
      expect(rtmpPushGuideEntries.map((e) => e.id),
          ['bilibili', 'douyin', 'kuaishou', 'youtube', 'twitch', 'wechat']);
      for (final e in rtmpPushGuideEntries) {
        expect(e.example, startsWith('rtmp://'), reason: e.id);
        expect(e.steps.length, greaterThanOrEqualTo(3), reason: e.id);
        expect(e.note, isNotNull, reason: e.id);
      }
    });

    test('全部文案有英文词条（en 环境不回退中文）', () {
      S.lang = 'en';
      addTearDown(() => S.lang = 'zh');
      for (final e in rtmpPushGuideEntries) {
        expect(S.tr(e.name), isNot(e.name), reason: e.id);
        expect(S.tr(e.example), isNot(contains('以')), reason: e.id);
        for (final s in e.steps) {
          expect(S.tr(s), isNot(s), reason: '${e.id}: $s');
        }
        expect(S.tr(e.note!), isNot(e.note), reason: e.id);
      }
      for (final s in [
        '如何获取推流地址',
        '已填入推流地址',
        '填入服务器与推流码',
        '先填入服务器地址',
        '先填入推流码',
      ]) {
        expect(S.tr(s), isNot(s), reason: s);
      }
    });
  });

  group('粘贴拆分 detectRtmpPaste', () {
    test('拼好的完整地址拆末段为推流码，认出平台', () {
      final r = detectRtmpPaste('rtmp://a.rtmp.youtube.com/live2/abcd-1234-efgh');
      expect(r.kind, RtmpPasteKind.full);
      expect(r.server, 'rtmp://a.rtmp.youtube.com/live2');
      expect(r.key, 'abcd-1234-efgh');
      expect(r.entry?.id, 'youtube');
      // 拆出的两栏喂回 parseRtmpTarget 必须成立。
      final t = parseRtmpTarget(r.server, r.key);
      expect(t.app, 'live2');
      expect(t.streamKey, 'abcd-1234-efgh');
    });

    test('B 站形态查询串整体是串流密钥', () {
      final r = detectRtmpPaste(
          'rtmp://live-push.bilivideo.com/live-bvc/?streamname=live_123&key=secret456');
      expect(r.kind, RtmpPasteKind.full);
      expect(r.server, 'rtmp://live-push.bilivideo.com/live-bvc');
      expect(r.key, '?streamname=live_123&key=secret456');
      expect(r.entry?.id, 'bilibili');
      expect(r.masked, isNot(contains('secret456')));
    });

    test('服务器 + 带标签推流码分行粘贴', () {
      final r = detectRtmpPaste(
          '服务器地址：rtmp://live.twitch.tv/app\n推流码：live_987654321_secret');
      expect(r.kind, RtmpPasteKind.full);
      expect(r.server, 'rtmp://live.twitch.tv/app');
      expect(r.key, 'live_987654321_secret');
      expect(r.entry?.id, 'twitch');
    });

    test('完整地址带 ?token= 查询串并入推流码', () {
      final r = detectRtmpPaste('rtmps://push.example.com/live/key123?token=abc');
      expect(r.kind, RtmpPasteKind.full);
      expect(r.server, 'rtmps://push.example.com/live');
      expect(r.key, 'key123?token=abc');
      expect(r.entry, isNull);
    });

    test('只有服务器地址报 serverOnly，不冒充完整', () {
      final r = detectRtmpPaste('rtmp://a.rtmp.youtube.com/live2');
      expect(r.kind, RtmpPasteKind.serverOnly);
      expect(r.server, 'rtmp://a.rtmp.youtube.com/live2');
      expect(r.key, isEmpty);
    });

    test('只有推流码报 keyOnly', () {
      final r = detectRtmpPaste('推流码：abcd1234efgh5678');
      expect(r.kind, RtmpPasteKind.keyOnly);
      expect(r.key, 'abcd1234efgh5678');
      expect(r.server, isEmpty);
      final bare = detectRtmpPaste('abcd1234efgh5678');
      expect(bare.kind, RtmpPasteKind.keyOnly);
    });

    test('非推流文本判 unknown', () {
      for (final s in ['', '你好世界', 'https://live.bilibili.com/12345']) {
        expect(detectRtmpPaste(s).kind, RtmpPasteKind.unknown, reason: s);
      }
    });
  });
}
