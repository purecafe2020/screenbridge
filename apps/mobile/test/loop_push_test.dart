import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/loop_push.dart';
import 'package:screenbridge_mobile/core/mp4_demuxer.dart';
import 'package:screenbridge_mobile/core/packaging.dart';

LoopItem item(String id, {bool enabled = true}) => LoopItem(
      id: id,
      kind: LoopItemKind.hlsUrl,
      title: id,
      source: 'https://example.com/$id.m3u8',
      enabled: enabled,
    );

LoopPushSink fakeSink(List<int> ts) => LoopPushSink(
      sendVideo: (t, _) => ts.add(t),
      sendAudio: (t, _) => ts.add(t),
    );

void main() {
  group('LoopItem JSON', () {
    test('往返一致，状态不持久化', () {
      final i = item('a')..status = '推流中';
      final back = LoopItem.fromJson(i.toJson());
      expect(back.id, 'a');
      expect(back.kind, LoopItemKind.hlsUrl);
      expect(back.enabled, isTrue);
      expect(back.status, '');
      expect(i.toJson().containsKey('status'), isFalse);
    });
  });

  group('reconnectBackoff', () {
    test('指数退避封顶 30 秒', () {
      expect(reconnectBackoff(0).inSeconds, 2);
      expect(reconnectBackoff(1).inSeconds, 4);
      expect(reconnectBackoff(3).inSeconds, 16);
      expect(reconnectBackoff(10).inSeconds, 30);
    });
  });

  group('LoopPushEngine', () {
    test('单次模式按序播完，跳过禁用项', () async {
      final played = <String>[];
      final engine = LoopPushEngine(
        items: [item('a'), item('b', enabled: false), item('c')],
        loop: false,
        sink: fakeSink([]),
        playItem: (i, sink, _) async => played.add(i.id),
        delay: (_) async {},
      );
      await engine.run();
      expect(played, ['a', 'c']);
      expect(engine.loopCount, 0);
    });

    test('出错条目跳过继续下一条', () async {
      final played = <String>[];
      final items = [item('a'), item('bad'), item('c')];
      final engine = LoopPushEngine(
        items: items,
        loop: false,
        sink: fakeSink([]),
        playItem: (i, sink, _) async {
          if (i.id == 'bad') throw Exception('源坏了');
          played.add(i.id);
        },
        delay: (_) async {},
      );
      await engine.run();
      expect(played, ['a', 'c']);
      expect(items[1].status, contains('跳过'));
    });

    test('循环模式轮次计数，stop 后停', () async {
      var plays = 0;
      late LoopPushEngine engine;
      engine = LoopPushEngine(
        items: [item('a')],
        loop: true,
        sink: fakeSink([]),
        playItem: (i, sink, _) async {
          plays++;
          if (plays >= 3) engine.stop();
        },
        delay: (_) async {},
      );
      await engine.run();
      expect(plays, 3);
      expect(engine.loopCount, 2);
    });

    test('断线退避重连后重播当前条目', () async {
      var attempts = 0;
      var reconnects = 0;
      final delays = <int>[];
      final engine = LoopPushEngine(
        items: [item('a')],
        loop: false,
        sink: fakeSink([]),
        playItem: (i, sink, _) async {
          attempts++;
          if (attempts == 1) {
            throw LoopConnectionException('断开');
          }
        },
        reconnect: () async => reconnects++,
        delay: (d) async => delays.add(d.inSeconds),
      );
      await engine.run();
      expect(attempts, 2);
      expect(reconnects, 1);
      expect(delays, [2]);
    });

    test('时间戳跨条目单调推进', () async {
      final ts = <int>[];
      final engine = LoopPushEngine(
        items: [item('a'), item('b')],
        loop: false,
        sink: fakeSink(ts),
        playItem: (i, sink, _) async {
          sink.emitVideo(0, Uint8List(1));
          sink.emitVideo(1000, Uint8List(1));
        },
        delay: (_) async {},
      );
      await engine.run();
      expect(ts, [0, 1000, 1100, 2100]);
    });
  });

  group('PushFanout 多通道', () {
    test('单路失败不影响其他路，全部断开才抛', () {
      final sent = <String>[];
      final bad = FanoutChannel(
        name: 'bad',
        sendVideo: (_, __) => throw Exception('down'),
        sendAudio: (_, __) => throw Exception('down'),
        delay: (_) async {},
      );
      final good = FanoutChannel(
        name: 'good',
        sendVideo: (_, __) => sent.add('v'),
        sendAudio: (_, __) => sent.add('a'),
        delay: (_) async {},
      );
      final fanout = PushFanout([bad, good]);
      fanout.emitVideo(0, Uint8List(1));
      fanout.emitAudio(0, Uint8List(1));
      expect(sent, ['v', 'a']);
      expect(bad.live, isFalse);
      expect(good.live, isTrue);
      good.live = false;
      expect(() => fanout.emitVideo(0, Uint8List(1)),
          throwsA(isA<LoopConnectionException>()));
    });

    test('断开通道后台退避重连恢复', () async {
      var reconnects = 0;
      final ch = FanoutChannel(
        name: 'x',
        sendVideo: (_, __) => throw Exception('down'),
        sendAudio: (_, __) {},
        reconnect: () async => reconnects++,
        delay: (_) async {},
      );
      expect(ch.trySendVideo(0, Uint8List(1)), isFalse);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(reconnects, 1);
      expect(ch.live, isTrue);
    });

    test('平台预设：抖音/快手/视频号无假地址，只有权限引导', () {
      for (final id in ['douyin', 'kuaishou', 'channels']) {
        final preset = pushPresets.firstWhere((p) => p.id == id);
        expect(preset.server, isEmpty);
        expect(preset.guidance, contains('权限'));
      }
      expect(pushPresets.firstWhere((p) => p.id == 'youtube').server,
          contains('rtmp.youtube.com'));
      expect(pushPresets.firstWhere((p) => p.id == 'twitch').server,
          contains('twitch.tv'));
    });
  });

  group('片头/片尾槽位顺序', () {
    final items = [
      item('intro')..slot = LoopItemSlot.intro,
      item('a'),
      item('b'),
      item('outro')..slot = LoopItemSlot.outro,
    ];
    test('首轮含片头片尾', () {
      final order = LoopPushEngine.orderForRound(items,
          round: 0, introEachLoop: false);
      expect(order.map((i) => i.id), ['intro', 'a', 'b', 'outro']);
    });
    test('后续轮次片头按设置', () {
      expect(
          LoopPushEngine.orderForRound(items, round: 1, introEachLoop: false)
              .map((i) => i.id),
          ['a', 'b', 'outro']);
      expect(
          LoopPushEngine.orderForRound(items, round: 1, introEachLoop: true)
              .map((i) => i.id),
          ['intro', 'a', 'b', 'outro']);
    });
    test('slot 持久化往返', () {
      final i = item('x')..slot = LoopItemSlot.outro;
      expect(LoopItem.fromJson(i.toJson()).slot, LoopItemSlot.outro);
      expect(item('y').toJson().containsKey('slot'), isFalse);
    });
  });

  group('PackagingSettings', () {
    test('JSON 往返 + 标题模板', () {
      final s = PackagingSettings(
          nickname: '小明', introEachLoop: true, bgColorValue: 0xFF000000);
      final back = PackagingSettings.fromJson(s.toJson());
      expect(back.nickname, '小明');
      expect(back.introEachLoop, isTrue);
      expect(back.bgColorValue, 0xFF000000);
      expect(
          renderTitleTemplate('{nickname} 的直播间 {date}',
              nickname: '小明', now: DateTime(2026, 12, 12)),
          '小明 的直播间 2026-12-12');
    });
  });

  group('parseMp4', () {
    test('合成 avc1+mp4a 文件解析样本与参数集', () {
      final bytes = buildSyntheticMp4();
      final info = parseMp4(bytes);
      expect(info.hasVideo, isTrue);
      expect(info.hasAudio, isTrue);
      expect(info.sps, isNotNull);
      expect(info.pps, isNotNull);
      expect(info.samples.where((s) => s.isVideo).length, 2);
      expect(info.samples.where((s) => !s.isVideo).length, 2);
      expect(info.audioChannels, 2);
      expect(info.audioSampleRateIndex, 4); // 44100
      // 样本 offset 指向真实数据
      final v = info.samples.firstWhere((s) => s.isVideo);
      expect(bytes.sublist(v.offset, v.offset + 4), [0, 0, 0, 2]);
    });

    test('非 MP4 如实报不支持', () {
      expect(() => parseMp4(Uint8List.fromList([1, 2, 3, 4])),
          throwsA(isA<Mp4Unsupported>()));
    });

    test('avccSampleToNals 拆长度前缀', () {
      final sample = Uint8List.fromList([
        0, 0, 0, 2, 0x65, 0x88, // IDR
        0, 0, 0, 1, 0x41, // non-IDR
      ]);
      final nals = avccSampleToNals(sample, 4);
      expect(nals.length, 2);
      expect(nals[0].type, 5);
      expect(nals[0].isKeyframe, isTrue);
      expect(nals[1].type, 1);
    });
  });
}

// —— 合成最小 MP4：ftyp + mdat + moov(avc1 轨 + mp4a 轨) ——

Uint8List box(String type, List<int> content) {
  final size = 8 + content.length;
  return Uint8List.fromList([
    (size >> 24) & 0xff, (size >> 16) & 0xff, (size >> 8) & 0xff, size & 0xff,
    ...type.codeUnits,
    ...content,
  ]);
}

List<int> u32(int v) =>
    [(v >> 24) & 0xff, (v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff];
List<int> u16(int v) => [(v >> 8) & 0xff, v & 0xff];

Uint8List buildSyntheticMp4() {
  // 样本数据：2 个视频样本（AVCC）+ 2 个音频样本
  const vSample = [0, 0, 0, 2, 0x65, 0x88]; // 6 字节
  const aSample = [0x11, 0x22, 0x33, 0x44]; // 4 字节
  final mdatContent = [...vSample, ...vSample, ...aSample, ...aSample];
  final ftyp = box('ftyp', [...'isom'.codeUnits, ...u32(0x200), ...'isom'.codeUnits]);
  final mdat = box('mdat', mdatContent);
  final mdatDataStart = ftyp.length + 8;
  final vChunkOffset = mdatDataStart;
  final aChunkOffset = mdatDataStart + vSample.length * 2;

  List<int> mdhd(int timescale) => [
        0, 0, 0, 0, // version/flags
        ...u32(0), ...u32(0), // creation/modification
        ...u32(timescale), ...u32(timescale), // timescale/duration
        ...u16(0x55c4), ...u16(0),
      ];
  List<int> hdlr(String handler) => [
        0, 0, 0, 0, ...u32(0), ...handler.codeUnits,
        ...u32(0), ...u32(0), ...u32(0),
      ];
  List<int> stts(int count, int delta) =>
      [0, 0, 0, 0, ...u32(1), ...u32(count), ...u32(delta)];
  List<int> stsz(List<int> sizes) => [
        0, 0, 0, 0, ...u32(0), ...u32(sizes.length),
        for (final s in sizes) ...u32(s),
      ];
  List<int> stsc(int perChunk) =>
      [0, 0, 0, 0, ...u32(1), ...u32(1), ...u32(perChunk), ...u32(1)];
  List<int> stco(int offset) => [0, 0, 0, 0, ...u32(1), ...u32(offset)];

  // avc1 entry：78 字节固定头 + avcC
  final sps = [0x67, 0x64, 0x00, 0x1f];
  final pps = [0x68, 0xee, 0x3c];
  final avcC = box('avcC', [
    1, 0x64, 0, 0x1f, 0xff, 0xe1,
    ...u16(sps.length), ...sps,
    1, ...u16(pps.length), ...pps,
  ]);
  final avc1 = box('avc1', [...List.filled(78, 0), ...avcC]);
  final vstsd = box('stsd', [0, 0, 0, 0, ...u32(1), ...avc1]);
  final vstbl = box('stbl', [
    ...vstsd,
    ...box('stts', stts(2, 1000)),
    ...box('stsc', stsc(2)),
    ...box('stsz', stsz([6, 6])),
    ...box('stco', stco(vChunkOffset)),
  ]);
  final vminf = box('minf', [...vstbl]);
  final vmdia = box('mdia', [
    ...box('mdhd', mdhd(1000)),
    ...box('hdlr', hdlr('vide')),
    ...vminf,
  ]);
  final vtrak = box('trak', [...vmdia]);

  // mp4a entry：28 字节固定头（channels@16, rate@24 相对 entry 内容）
  final mp4aContent = List<int>.filled(28, 0);
  mp4aContent[16] = 0;
  mp4aContent[17] = 2; // channels
  const rate = 44100 << 16;
  mp4aContent[24] = (rate >> 24) & 0xff;
  mp4aContent[25] = (rate >> 16) & 0xff;
  mp4aContent[26] = (rate >> 8) & 0xff;
  mp4aContent[27] = rate & 0xff;
  final mp4a = box('mp4a', mp4aContent);
  final astsd = box('stsd', [0, 0, 0, 0, ...u32(1), ...mp4a]);
  final astbl = box('stbl', [
    ...astsd,
    ...box('stts', stts(2, 1024)),
    ...box('stsc', stsc(2)),
    ...box('stsz', stsz([4, 4])),
    ...box('stco', stco(aChunkOffset)),
  ]);
  final aminf = box('minf', [...astbl]);
  final amd = box('mdia', [
    ...box('mdhd', mdhd(44100)),
    ...box('hdlr', hdlr('soun')),
    ...aminf,
  ]);
  final atrak = box('trak', [...amd]);

  final moov = box('moov', [...vtrak, ...atrak]);
  return Uint8List.fromList([...ftyp, ...mdat, ...moov]);
}
