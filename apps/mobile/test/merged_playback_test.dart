import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/merged_playback.dart';
import 'package:screenbridge_mobile/core/mp4_demuxer.dart';
import 'package:screenbridge_mobile/core/stream_player.dart';

void main() {
  group('回归守卫：国内 CDN 直连（抖音 v0.20.2 已验证路径）', () {
    test('抖音/B站/腾讯主机判定为国内', () {
      expect(isDomesticCdnHost('v3-dy-o.zjcdn.com'), isFalse); // 未知后缀不猜
      expect(isDomesticCdnHost('www.douyin.com'), isTrue);
      expect(isDomesticCdnHost('v.douyin.com'), isTrue);
      expect(isDomesticCdnHost('upos-sz-mirrorcos.bilivideo.com'), isTrue);
      expect(isDomesticCdnHost('finder.video.qq.com'), isTrue);
      expect(isDomesticCdnHost('video.twimg.com'), isFalse);
      expect(isDomesticCdnHost('rr3---sn.googlevideo.com'), isFalse);
    });
    test('系统代理只喂海外主机，国内与本机永远直连', () {
      expect(
          shouldUseSystemProxy(
              url: 'https://v.douyin.com/abc/',
              variant: PlaybackVariant.normal,
              hasProxy: true),
          isFalse);
      expect(
          shouldUseSystemProxy(
              url: 'https://video.twimg.com/x.mp4',
              variant: PlaybackVariant.normal,
              hasProxy: true),
          isTrue);
      expect(
          shouldUseSystemProxy(
              url: 'http://127.0.0.1:1234/wx0.mp4',
              variant: PlaybackVariant.normal,
              hasProxy: true),
          isFalse);
      expect(
          shouldUseSystemProxy(
              url: 'https://video.twimg.com/x.mp4',
              variant: PlaybackVariant.noProxy,
              hasProxy: true),
          isFalse);
    });
    test('抖音播放头拆分保持 Referer+UA 各一份、无多余头', () {
      final split = splitPlaybackHeaders({
        'Referer': 'https://www.douyin.com/',
        'User-Agent': 'mobile-ua',
      });
      expect(split.referrer, 'https://www.douyin.com/');
      expect(split.userAgent, 'mobile-ua');
      expect(split.rest, isEmpty);
    });
    test('demuxer 强制形态：未强制过不写属性，强制过才复位', () {
      expect(playbackDemuxerProperties('https://v.douyin.com/x/'), isEmpty);
      expect(
          playbackDemuxerProperties(
              'https://manifest.googlevideo.com/api/manifest/hls/x'),
          {
            'demuxer-lavf-format': 'hls',
            'reset-on-next-file': 'demuxer-lavf-format'
          });
      expect(
          playbackDemuxerProperties('https://v.douyin.com/x/',
              previouslyForced: true),
          isEmpty);
    });
    test('看门狗：缓冲真实推进时不打断慢源', () {
      expect(
          watchdogNextStage(
            stage: PlaybackFallbackStage.primary,
            elapsed: const Duration(seconds: 30),
            positionAdvanced: false,
            canLowerQuality: true,
            bufferingProgress: true,
          ),
          isNull);
    });
  });

  group('合并后播放 mergeMp4PairToFlv', () {
    test('合成 MP4 配对合并为 FLV：头正确且含音视频 tag', () {
      final bytes = buildSyntheticMp4();
      final flv = mergeMp4PairToFlv(bytes, bytes);
      expect(flv.sublist(0, 3), [0x46, 0x4C, 0x56]); // FLV
      // 扫描 tag 类型：应同时出现视频(9)与音频(8)
      var offset = 13;
      final types = <int>{};
      while (offset + 11 <= flv.length) {
        final type = flv[offset];
        final size =
            (flv[offset + 1] << 16) | (flv[offset + 2] << 8) | flv[offset + 3];
        types.add(type);
        offset += 11 + size + 4;
      }
      expect(types, containsAll([8, 9]));
      expect(offset, flv.length);
    });
    test('fMP4 配对（moof/trun）可合并：YouTube adaptive 形态', () {
      final bytes = buildSyntheticFmp4();
      final info = parseMp4(bytes);
      expect(info.hasVideo, isTrue);
      expect(info.hasAudio, isTrue);
      expect(info.samples.where((s) => s.isVideo).length, 2);
      expect(info.samples.where((s) => !s.isVideo).length, 2);
      final flv = mergeMp4PairToFlv(bytes, bytes);
      expect(flv.sublist(0, 3), [0x46, 0x4C, 0x56]);
    });
    test('非 MP4 如实抛不支持（调用方回退外挂音轨）', () {
      expect(
          () => mergeMp4PairToFlv(
              Uint8List.fromList([1, 2, 3]), Uint8List.fromList([4, 5, 6])),
          throwsA(isA<Mp4Unsupported>()));
    });
    test('缓存键忽略签名查询串', () {
      final a = MergedPlayback.cacheKeyFor(
          'https://rr.googlevideo.com/videoplayback?itag=137&expire=1&sig=a',
          'https://rr.googlevideo.com/videoplayback?itag=140&expire=1&sig=b');
      final b = MergedPlayback.cacheKeyFor(
          'https://rr.googlevideo.com/videoplayback?itag=137&expire=2&sig=c',
          'https://rr.googlevideo.com/videoplayback?itag=140&expire=2&sig=d');
      expect(a, b); // 同视频同轨道、签名刷新仍命中
      final other = MergedPlayback.cacheKeyFor(
          'https://rr.googlevideo.com/videoplayback?itag=136&expire=1',
          'https://rr.googlevideo.com/videoplayback?itag=140&expire=1');
      expect(other, isNot(a)); // 不同清晰度不撞键
    });
  });
}

// —— 合成最小 MP4：ftyp + mdat + moov(avc1 轨 + mp4a 轨) ——

Uint8List box(String type, List<int> content) {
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

List<int> u32(int v) =>
    [(v >> 24) & 0xff, (v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff];
List<int> u16(int v) => [(v >> 8) & 0xff, v & 0xff];

Uint8List buildSyntheticMp4() {
  // 样本数据：2 个视频样本（AVCC）+ 2 个音频样本
  const vSample = [0, 0, 0, 2, 0x65, 0x88]; // 6 字节
  const aSample = [0x11, 0x22, 0x33, 0x44]; // 4 字节
  final mdatContent = [...vSample, ...vSample, ...aSample, ...aSample];
  final ftyp =
      box('ftyp', [...'isom'.codeUnits, ...u32(0x200), ...'isom'.codeUnits]);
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
        0,
        0,
        0,
        0,
        ...u32(0),
        ...handler.codeUnits,
        ...u32(0),
        ...u32(0),
        ...u32(0),
      ];
  List<int> stts(int count, int delta) =>
      [0, 0, 0, 0, ...u32(1), ...u32(count), ...u32(delta)];
  List<int> stsz(List<int> sizes) => [
        0,
        0,
        0,
        0,
        ...u32(0),
        ...u32(sizes.length),
        for (final s in sizes) ...u32(s),
      ];
  List<int> stsc(int perChunk) =>
      [0, 0, 0, 0, ...u32(1), ...u32(1), ...u32(perChunk), ...u32(1)];
  List<int> stco(int offset) => [0, 0, 0, 0, ...u32(1), ...u32(offset)];

  // avc1 entry：78 字节固定头 + avcC
  final sps = [0x67, 0x64, 0x00, 0x1f];
  final pps = [0x68, 0xee, 0x3c];
  final avcC = box('avcC', [
    1,
    0x64,
    0,
    0x1f,
    0xff,
    0xe1,
    ...u16(sps.length),
    ...sps,
    1,
    ...u16(pps.length),
    ...pps,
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

/// 合成 fMP4：moov(stsz 空 + mvex/trex) + moof×2 + mdat×2。
Uint8List buildSyntheticFmp4() {
  const vSample = [0, 0, 0, 2, 0x65, 0x88];
  const aSample = [0x11, 0x22, 0x33, 0x44];
  final ftyp =
      box('ftyp', [...'iso5'.codeUnits, ...u32(0x200), ...'iso5'.codeUnits]);
  List<int> mdhd(int ts) => [
        0,
        0,
        0,
        0,
        ...u32(0),
        ...u32(0),
        ...u32(ts),
        ...u32(0),
        ...u16(0x55c4),
        ...u16(0)
      ];
  List<int> hdlr(String h) =>
      [0, 0, 0, 0, ...u32(0), ...h.codeUnits, ...u32(0), ...u32(0), ...u32(0)];
  List<int> tkhd(int id) =>
      [0, 0, 0, 7, ...u32(0), ...u32(0), ...u32(id), ...u32(0), ...u32(0)];
  List<int> emptyStbl(Uint8List entry) => [
        ...box('stsd', [0, 0, 0, 0, ...u32(1), ...entry]),
        ...box('stts', [0, 0, 0, 0, ...u32(0)]),
        ...box('stsc', [0, 0, 0, 0, ...u32(0)]),
        ...box('stsz', [0, 0, 0, 0, ...u32(0), ...u32(0)]),
        ...box('stco', [0, 0, 0, 0, ...u32(0)]),
      ];
  final sps = [0x67, 0x64, 0x00, 0x1f];
  final pps = [0x68, 0xee, 0x3c];
  final avcC = box('avcC', [
    1,
    0x64,
    0,
    0x1f,
    0xff,
    0xe1,
    ...u16(sps.length),
    ...sps,
    1,
    ...u16(pps.length),
    ...pps
  ]);
  final avc1 = box('avc1', [...List.filled(78, 0), ...avcC]);
  final vtrak = box('trak', [
    ...box('tkhd', tkhd(1)),
    ...box('mdia', [
      ...box('mdhd', mdhd(1000)),
      ...box('hdlr', hdlr('vide')),
      ...box('minf', [...box('stbl', emptyStbl(avc1))]),
    ]),
  ]);
  final mp4aContent = List<int>.filled(28, 0);
  mp4aContent[17] = 2;
  const rate = 44100 << 16;
  mp4aContent[24] = (rate >> 24) & 0xff;
  mp4aContent[25] = (rate >> 16) & 0xff;
  mp4aContent[26] = (rate >> 8) & 0xff;
  mp4aContent[27] = rate & 0xff;
  final atrak = box('trak', [
    ...box('tkhd', tkhd(2)),
    ...box('mdia', [
      ...box('mdhd', mdhd(44100)),
      ...box('hdlr', hdlr('soun')),
      ...box('minf', [...box('stbl', emptyStbl(box('mp4a', mp4aContent)))]),
    ]),
  ]);
  List<int> trex(int id, int dur, int size) => [
        ...box('trex', [
          0,
          0,
          0,
          0,
          ...u32(id),
          ...u32(1),
          ...u32(dur),
          ...u32(size),
          ...u32(0)
        ])
      ];
  final moov = box('moov', [
    ...vtrak,
    ...atrak,
    ...box('mvex', [...trex(1, 1000, 6), ...trex(2, 1024, 4)]),
  ]);
  // moof: mfhd + traf(tfhd default-base-is-moof, tfdt, trun data-offset+sizes)
  Uint8List moof(int trackId, int sampleSize) {
    final tfhd =
        box('tfhd', [0, 0x02, 0, 0, ...u32(trackId)]); // flags 0x020000
    final tfdt = box('tfdt', [0, 0, 0, 0, ...u32(0)]);
    // trun flags: data-offset(0x1) + sample-size(0x200); placeholder offset
    final trun = box('trun', [
      0,
      0,
      0x02,
      0x01,
      ...u32(2),
      ...u32(0),
      ...u32(sampleSize),
      ...u32(sampleSize)
    ]);
    final traf = box('traf', [...tfhd, ...tfdt, ...trun]);
    final mfhd = box('mfhd', [0, 0, 0, 0, ...u32(1)]);
    final whole = box('moof', [...mfhd, ...traf]);
    // data-offset = moof 总长 + mdat 头 8，样本紧跟 mdat 头
    final dataOffset = whole.length + 8;
    final patched = Uint8List.fromList(whole);
    // trun data-offset 位置：moof头8+mfhd+traf头8+tfhd+tfdt+trun头8+ver/flags4+count4
    final pos = 8 + mfhd.length + 8 + tfhd.length + tfdt.length + 8 + 4 + 4;
    patched[pos] = (dataOffset >> 24) & 0xff;
    patched[pos + 1] = (dataOffset >> 16) & 0xff;
    patched[pos + 2] = (dataOffset >> 8) & 0xff;
    patched[pos + 3] = dataOffset & 0xff;
    return patched;
  }

  final vMoof = moof(1, 6);
  final vMdat = box('mdat', [...vSample, ...vSample]);
  final aMoof = moof(2, 4);
  final aMdat = box('mdat', [...aSample, ...aSample]);
  return Uint8List.fromList(
      [...ftyp, ...moov, ...vMoof, ...vMdat, ...aMoof, ...aMdat]);
}
