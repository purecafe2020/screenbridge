import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/distribution.dart';
import 'package:screenbridge_mobile/core/share_channels.dart';

ShareChannel _ch(String id) => shareChannels.firstWhere((c) => c.id == id);

Future<Uint8List> _solidPng(int w, int h) async {
  final rec = ui.PictureRecorder();
  final canvas = Canvas(rec);
  canvas.drawRect(
    Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
    Paint()..color = const Color(0xFF336699),
  );
  final img = await rec.endRecording().toImage(w, h);
  final data = await img.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('splitTopics + adaptCaption', () {
    test('extracts topics from caption text', () {
      final (body, topics) = splitTopics('今晚的球赛太精彩了 #足球 #世界杯');
      expect(body, '今晚的球赛太精彩了');
      expect(topics, ['足球', '世界杯']);
    });

    test('weibo uses #topic# pairs', () {
      final s = adaptCaption(
        base: '今晚的球赛太精彩了',
        topics: ['足球', '世界杯'],
        channel: _ch('weibo'),
      );
      expect(s, '今晚的球赛太精彩了 #足球# #世界杯#');
    });

    test('douyin and xhs use #topic', () {
      final s = adaptCaption(
        base: '测试',
        topics: ['日常'],
        channel: _ch('douyin'),
      );
      expect(s, '测试 #日常');
      final x = adaptCaption(
        base: '测试',
        topics: ['日常'],
        channel: _ch('xhs'),
      );
      expect(x, '测试 #日常');
    });

    test('plain channels keep topics as text; stray # stripped', () {
      final s = adaptCaption(
        base: '测试',
        topics: ['#日常'],
        channel: _ch('wechat'),
      );
      expect(s, '测试 日常');
    });

    test('channel specs are set where expected', () {
      expect(_ch('xhs').imageAspect, 3 / 4);
      expect(_ch('douyin').videoAspect, 9 / 16);
      expect(_ch('bilibili').videoAspect, 16 / 9);
      expect(_ch('wechat').imageAspect, isNull);
    });
  });

  group('buildImageVariant', () {
    test('crops landscape to xiaohongshu 3:4 portrait', () async {
      final src = await _solidPng(160, 90);
      final variant = await buildImageVariant(src, _ch('xhs'));
      expect(variant, isNotNull);
      final codec = await ui.instantiateImageCodec(variant!);
      final img = (await codec.getNextFrame()).image;
      expect(img.width / img.height, closeTo(3 / 4, 0.02));
      expect(img.height, 90);
    });

    test('returns null when the channel has no aspect preference', () async {
      final src = await _solidPng(160, 90);
      expect(await buildImageVariant(src, _ch('wechat')), isNull);
    });

    test('plan builds per-channel captions and variants together', () async {
      final src = await _solidPng(160, 90);
      final plan = await planImageDistribution(
        png: src,
        caption: '好看 #电视墙',
        channels: [_ch('xhs'), _ch('weibo'), _ch('wechat')],
      );
      expect(plan.length, 3);
      expect(plan[0].caption, '好看 #电视墙');
      expect(plan[0].variantPng, isNotNull);
      expect(plan[1].caption, '好看 #电视墙#');
      expect(plan[2].caption, '好看 电视墙');
      expect(plan[2].variantPng, isNull);
    });
  });

  group('planVideoDistribution', () {
    test('adapts captions per channel, never makes variants', () {
      final items = planVideoDistribution(
        caption: '夜景 #随手拍',
        channels: [_ch('weibo'), _ch('xhs')],
      );
      expect(items.length, 2);
      expect(items[0].caption, '夜景 #随手拍#');
      expect(items[1].caption, '夜景 #随手拍');
      expect(items.every((i) => i.variantPng == null), isTrue);
    });
  });

  group('aspectMismatch', () {
    test('flags landscape source vs portrait recommendation', () {
      expect(aspectMismatch(16 / 9, 9 / 16), isTrue);
      expect(aspectMismatch(16 / 9, 16 / 9), isFalse);
      expect(aspectMismatch(16 / 9, null), isFalse);
    });
  });

  group('PublishQueue', () {
    test('advances through published/skipped and collects published', () {
      final items = planVideoDistribution(
        caption: 'x',
        channels: [
          _ch('weibo'),
          _ch('xhs'),
          _ch('wechat'),
        ],
      );
      final q = PublishQueue(items);
      expect(q.isFinished, isFalse);
      expect(q.currentItem!.channel.id, _ch('weibo').id);
      q.markPublished();
      expect(q.statusAt(0), QueueStatus.published);
      q.markSkipped();
      expect(q.statusAt(1), QueueStatus.skipped);
      expect(q.isFinished, isFalse);
      q.markPublished();
      expect(q.isFinished, isTrue);
      expect(q.currentItem, isNull);
      expect(q.publishedCount, 2);
      expect(
        q.publishedChannels.map((c) => c.id),
        [_ch('weibo').id, _ch('wechat').id],
      );
      // 走完后再标记不越界
      q.markPublished();
      expect(q.publishedCount, 2);
    });
  });
}
