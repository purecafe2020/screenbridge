import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/bgm_track.dart';
import 'package:screenbridge_mobile/core/loop_push.dart';
import 'package:screenbridge_mobile/core/smart_fill.dart';

/// 合成 ADTS 帧（LC, 44100, 双声道），payload 填标记字节。
Uint8List adtsFrame(int marker, {int payloadLen = 20, int rateIdx = 4}) {
  final frameLen = 7 + payloadLen;
  return Uint8List.fromList([
    0xFF,
    0xF1,
    (1 << 6) | (rateIdx << 2) | (2 >> 2),
    ((2 & 3) << 6) | (frameLen >> 11),
    (frameLen >> 3) & 0xFF,
    ((frameLen & 7) << 5) | 0x1F,
    0xFC,
    ...List.filled(payloadLen, marker),
  ]);
}

Uint8List adtsTrack(int frames) => Uint8List.fromList([
      for (var i = 0; i < frames; i++) ...adtsFrame(i),
    ]);

void main() {
  group('parseBgmTrackBytes', () {
    test('ADTS 裸流解析帧数/采样率/时长', () {
      final track = parseBgmTrackBytes(adtsTrack(43), path: 'bgm.aac');
      expect(track.frames.length, 43);
      expect(track.sampleRate, 44100);
      expect(track.channels, 2);
      // 43 帧 * 1024/44100 ≈ 998ms
      expect(track.durationMs, closeTo(998, 2));
    });

    test('非 AAC 格式如实拒绝（不假装转码）', () {
      expect(() => parseBgmTrackBytes(adtsTrack(3), path: 'bgm.mp3'),
          throwsA(isA<BgmUnsupported>()));
      expect(() => parseBgmTrackBytes(Uint8List(0), path: 'bgm.aac'),
          throwsA(isA<BgmUnsupported>()));
    });

    test('参数中途变化拒绝', () {
      final bytes =
          Uint8List.fromList([...adtsFrame(1), ...adtsFrame(2, rateIdx: 3)]);
      expect(() => parseBgmTrackBytes(bytes, path: 'bgm.aac'),
          throwsA(isA<BgmUnsupported>()));
    });

    test('m4a/mp4 抽 AAC 音轨', () {
      final track =
          parseBgmTrackBytes(buildMp4(withAudio: true), path: 'voice.m4a');
      expect(track.frames.length, 2);
      expect(track.sampleRate, 44100);
      expect(track.channels, 2);
    });

    test('无音轨 mp4 如实拒绝', () {
      expect(
          () => parseBgmTrackBytes(buildMp4(withAudio: false),
              path: 'silent.mp4'),
          throwsA(isA<BgmUnsupported>()));
    });
  });

  group('BgmCursor 循环铺轨', () {
    test('advanceTo 按时间戳吐帧、循环取模、时间戳单调', () {
      final track = parseBgmTrackBytes(adtsTrack(10), path: 'b.aac');
      final cursor = BgmCursor(track);
      expect(cursor.advanceTo(0), isEmpty);
      final first = cursor.advanceTo(1000);
      // 帧时长 23.22ms，ts<1000 共 44 帧（0..43）
      expect(first.length, 44);
      expect(first.first.tsMs, 0);
      expect(first.last.tsMs, lessThan(1000));
      for (var i = 1; i < first.length; i++) {
        expect(first[i].tsMs, greaterThan(first[i - 1].tsMs));
      }
      // 第 10 帧起循环回第 0 帧（marker 字节一致）
      expect(first[10].frame.data.first, first[0].frame.data.first);
      // 不前进不重复吐
      expect(cursor.advanceTo(1000), isEmpty);
      final rest = cursor.finish(2000);
      expect(rest.first.tsMs, greaterThanOrEqualTo(1000));
      expect(rest.last.tsMs, lessThan(2000));
    });
  });

  group('无人推流无声源铺配乐（端到端）', () {
    test('无声竖屏本地文件：BGM 交织推流 + 填充如实提示', () async {
      final dir = await Directory.systemTemp.createTemp('sb_bgm_test_');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/silent.mp4');
      await file.writeAsBytes(buildMp4(withAudio: false));

      final videoTags = <({int ts, Uint8List payload})>[];
      final audioTags = <({int ts, Uint8List payload})>[];
      final logs = <String>[];
      final sink = LoopPushSink(
        sendVideo: (ts, p) => videoTags.add((ts: ts, payload: p)),
        sendAudio: (ts, p) => audioTags.add((ts: ts, payload: p)),
      );
      final bgm = parseBgmTrackBytes(adtsTrack(10), path: 'b.aac');
      await playLoopItem(
        LoopItem(
            id: 'x',
            kind: LoopItemKind.localFile,
            title: 'x',
            source: file.path),
        sink,
        () => false,
        smartFillMode: SmartFillMode.blur,
        bgm: bgm,
        onLog: logs.add,
      );
      expect(videoTags, isNotEmpty);
      // 音频 = 1 个 sequence header + 铺满 1000ms 的 44 帧
      expect(audioTags.length, 45);
      expect(audioTags.first.payload.sublist(0, 2), [0xAF, 0x00]);
      expect(audioTags[1].payload.sublist(0, 2), [0xAF, 0x01]);
      for (var i = 1; i < audioTags.length; i++) {
        expect(audioTags[i].ts, greaterThanOrEqualTo(audioTags[i - 1].ts));
      }
      expect(logs.any((l) => l.contains('配乐')), isTrue);
      // SPS 为 720x1280：填充开启时如实提示需转码、推原画面
      expect(logs.any((l) => l.contains('智能填充')), isTrue);
    });

    test('源有声时跳过配乐并如实提示，原声照常', () async {
      final dir = await Directory.systemTemp.createTemp('sb_bgm_test_');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/with_audio.mp4');
      await file.writeAsBytes(buildMp4(withAudio: true));

      final audioTags = <({int ts, Uint8List payload})>[];
      final logs = <String>[];
      final sink = LoopPushSink(
        sendVideo: (ts, p) {},
        sendAudio: (ts, p) => audioTags.add((ts: ts, payload: p)),
      );
      final bgm = parseBgmTrackBytes(adtsTrack(10), path: 'b.aac');
      await playLoopItem(
        LoopItem(
            id: 'y',
            kind: LoopItemKind.localFile,
            title: 'y',
            source: file.path),
        sink,
        () => false,
        bgm: bgm,
        onLog: logs.add,
      );
      // 只有源自己的 2 帧 + sequence header，没有 BGM 帧混入
      expect(audioTags.length, 3);
      expect(logs.any((l) => l.contains('跳过配乐')), isTrue);
    });
  });
}

// —— 合成最小 MP4：avc1 轨（SPS=720x1280）+ 可选 mp4a 轨 ——

Uint8List _box(String type, List<int> content) {
  final size = 8 + content.length;
  return Uint8List.fromList([
    (size >> 24) & 0xff,
    (size >> 16) & 0xff,
    (size >> 8) & 0xff,
    size & 0xff,
    ...type.codeUnits,
    ...content,
  ]);
}

List<int> _u32(int v) =>
    [(v >> 24) & 0xff, (v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff];
List<int> _u16(int v) => [(v >> 8) & 0xff, v & 0xff];

Uint8List buildMp4({required bool withAudio}) {
  const vSample = [0, 0, 0, 2, 0x65, 0x88];
  const aSample = [0x11, 0x22, 0x33, 0x44];
  final mdatContent = [
    ...vSample,
    ...vSample,
    ...vSample,
    if (withAudio) ...[...aSample, ...aSample],
  ];
  final ftyp =
      _box('ftyp', [...'isom'.codeUnits, ..._u32(0x200), ...'isom'.codeUnits]);
  final mdat = _box('mdat', mdatContent);
  final dataStart = ftyp.length + 8;
  final aChunkOffset = dataStart + vSample.length * 3;

  List<int> mdhd(int timescale) => [
        0,
        0,
        0,
        0,
        ..._u32(0),
        ..._u32(0),
        ..._u32(timescale),
        ..._u32(timescale),
        ..._u16(0x55c4),
        ..._u16(0),
      ];
  List<int> hdlr(String handler) => [
        0,
        0,
        0,
        0,
        ..._u32(0),
        ...handler.codeUnits,
        ..._u32(0),
        ..._u32(0),
        ..._u32(0),
      ];
  List<int> stts(int count, int delta) =>
      [0, 0, 0, 0, ..._u32(1), ..._u32(count), ..._u32(delta)];
  List<int> stsz(List<int> sizes) => [
        0,
        0,
        0,
        0,
        ..._u32(0),
        ..._u32(sizes.length),
        for (final s in sizes) ..._u32(s),
      ];
  List<int> stsc(int perChunk) =>
      [0, 0, 0, 0, ..._u32(1), ..._u32(1), ..._u32(perChunk), ..._u32(1)];
  List<int> stco(int offset) => [0, 0, 0, 0, ..._u32(1), ..._u32(offset)];

  // 真实 x264 720x1280 SPS/PPS
  const sps = [
    0x67,
    0x64,
    0x00,
    0x1f,
    0xac,
    0xd9,
    0x40,
    0xb4,
    0x0a,
    0x1b,
    0x01,
    0x10,
    0x00,
    0x00,
    0x03,
    0x00,
    0x10,
    0x00,
    0x00,
    0x03,
    0x03,
    0xc0,
    0xf1,
    0x83,
    0x19,
    0x60,
  ];
  const pps = [0x68, 0xeb, 0xe3, 0xcb, 0x22, 0xc0];
  final avcC = _box('avcC', [
    1,
    0x64,
    0,
    0x1f,
    0xff,
    0xe1,
    ..._u16(sps.length),
    ...sps,
    1,
    ..._u16(pps.length),
    ...pps,
  ]);
  final avc1 = _box('avc1', [...List.filled(78, 0), ...avcC]);
  final vstbl = _box('stbl', [
    ..._box('stsd', [0, 0, 0, 0, ..._u32(1), ...avc1]),
    ..._box('stts', stts(3, 500)),
    ..._box('stsc', stsc(3)),
    ..._box('stsz', stsz([6, 6, 6])),
    ..._box('stco', stco(dataStart)),
  ]);
  final vtrak = _box('trak', [
    ..._box('mdia', [
      ..._box('mdhd', mdhd(1000)),
      ..._box('hdlr', hdlr('vide')),
      ..._box('minf', [...vstbl]),
    ]),
  ]);

  final tracks = [vtrak];
  if (withAudio) {
    final mp4aContent = List<int>.filled(28, 0);
    mp4aContent[17] = 2; // channels
    const rate = 44100 << 16;
    mp4aContent[24] = (rate >> 24) & 0xff;
    mp4aContent[25] = (rate >> 16) & 0xff;
    mp4aContent[26] = (rate >> 8) & 0xff;
    mp4aContent[27] = rate & 0xff;
    final astbl = _box('stbl', [
      ..._box('stsd', [
        0,
        0,
        0,
        0,
        ..._u32(1),
        ..._box('mp4a', mp4aContent),
      ]),
      ..._box('stts', stts(2, 1024)),
      ..._box('stsc', stsc(2)),
      ..._box('stsz', stsz([4, 4])),
      ..._box('stco', stco(aChunkOffset)),
    ]);
    tracks.add(_box('trak', [
      ..._box('mdia', [
        ..._box('mdhd', mdhd(44100)),
        ..._box('hdlr', hdlr('soun')),
        ..._box('minf', [...astbl]),
      ]),
    ]));
  }
  final moov = _box('moov', [for (final t in tracks) ...t]);
  return Uint8List.fromList([...ftyp, ...mdat, ...moov]);
}
