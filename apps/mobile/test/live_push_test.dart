import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:screenbridge_mobile/core/flv_muxer.dart';
import 'package:screenbridge_mobile/core/hls_playlist.dart';
import 'package:screenbridge_mobile/core/live_clip.dart';
import 'package:screenbridge_mobile/core/live_push.dart';
import 'package:screenbridge_mobile/core/rtmp.dart';
import 'package:screenbridge_mobile/core/ts_demuxer.dart';

void main() {
  group('parseRtmpTarget', () {
    test('服务器 + 独立推流码', () {
      final t = parseRtmpTarget('rtmp://live.example.com/live', 'key123');
      expect(t.host, 'live.example.com');
      expect(t.port, 1935);
      expect(t.app, 'live');
      expect(t.streamKey, 'key123');
      expect(t.tcUrl, 'rtmp://live.example.com:1935/live');
    });

    test('完整地址含推流码，码栏留空', () {
      final t = parseRtmpTarget('rtmp://a.rtmp.youtube.com/live2/abcd-efgh', '');
      expect(t.app, 'live2');
      expect(t.streamKey, 'abcd-efgh');
    });

    test('rtmps 默认 443，显式端口保留', () {
      expect(parseRtmpTarget('rtmps://h/app', 'k').port, 443);
      expect(parseRtmpTarget('rtmp://h:1936/app', 'k').port, 1936);
    });

    test('推流码永不出现在脱敏展示里', () {
      final t = parseRtmpTarget('rtmp://h/live', 'super-secret-key');
      expect(t.masked.contains('super-secret-key'), isFalse);
      expect(t.toString().contains('super-secret-key'), isFalse);
      expect(t.tcUrl.contains('super-secret-key'), isFalse);
    });

    test('非法输入如实报错', () {
      expect(() => parseRtmpTarget('', 'k'), throwsA(isA<RtmpTargetException>()));
      expect(() => parseRtmpTarget('http://h/app', 'k'),
          throwsA(isA<RtmpTargetException>()));
      expect(() => parseRtmpTarget('rtmp://h', 'k'),
          throwsA(isA<RtmpTargetException>()));
      expect(() => parseRtmpTarget('rtmp://h/app', ''),
          throwsA(isA<RtmpTargetException>()));
    });
  });

  group('AMF0', () {
    test('encode/decode roundtrip', () {
      final data = amf0Encode([
        'connect',
        1,
        {'app': 'live', 'tcUrl': 'rtmp://h/live'},
        null,
        true,
      ]);
      final values = amf0Decode(data);
      expect(values[0], 'connect');
      expect(values[1], 1.0);
      expect((values[2] as Map)['app'], 'live');
      expect(values[3], isNull);
      expect(values[4], isTrue);
    });
  });

  group('rtmpChunkEncode', () {
    test('fmt0 头 + 分片 fmt3', () {
      final payload = Uint8List(9000);
      final out = rtmpChunkEncode(
        chunkStreamId: 6,
        messageTypeId: 9,
        messageStreamId: 1,
        timestampMs: 1000,
        payload: payload,
        chunkSize: 4096,
      );
      expect(out[0], 6); // fmt0 + csid 6
      expect((out[1] << 16) | (out[2] << 8) | out[3], 1000);
      expect((out[4] << 16) | (out[5] << 8) | out[6], 9000);
      expect(out[7], 9);
      // 9000 = 4096 + 4096 + 808，两个 fmt3 头
      expect(out.length, 12 + 9000 + 2);
      expect(out[12 + 4096], 0xC6);
    });

    test('扩展时间戳', () {
      final out = rtmpChunkEncode(
        chunkStreamId: 6,
        messageTypeId: 9,
        messageStreamId: 1,
        timestampMs: 0x1000000,
        payload: Uint8List(4),
      );
      expect((out[1] << 16) | (out[2] << 8) | out[3], 0xFFFFFF);
      expect(out.length, 12 + 4 + 4);
    });
  });

  group('PushStateMachine', () {
    test('正常流转', () {
      final m = PushStateMachine();
      expect(m.canStart, isTrue);
      m.beginConnect();
      expect(m.canStop, isTrue);
      m.markLive();
      m.beginStop();
      m.markStopped();
      expect(m.phase, PushPhase.idle);
    });

    test('非法流转抛错，错误后可重试', () {
      final m = PushStateMachine();
      expect(() => m.markLive(), throwsStateError);
      m.beginConnect();
      expect(() => m.beginConnect(), throwsStateError);
      m.markError('boom');
      expect(m.canStart, isTrue);
      expect(m.errorMessage, 'boom');
    });
  });

  group('relayGate', () {
    test('免费版先升级，注册版未确认先确认', () {
      expect(relayGate(isPro: false, consented: false), RelayGate.needsPro);
      expect(relayGate(isPro: false, consented: true), RelayGate.needsPro);
      expect(relayGate(isPro: true, consented: false),
          RelayGate.needsConsent);
      expect(relayGate(isPro: true, consented: true), RelayGate.ok);
    });
  });

  group('AnnexBParser + H264FlvMuxer', () {
    Uint8List nal(int type, List<int> body) =>
        Uint8List.fromList([0, 0, 0, 1, type, ...body]);
    final sps = nal(7, [0x64, 0x00, 0x1F, 0xAC]);
    final pps = nal(8, [0xCE, 0x38]);
    // IDR slice：first_mb_in_slice ue(v)=0 → 首字节最高位 1
    final idr = nal(5, [0x80, 0x11, 0x22]);
    final pFrame = nal(1, [0x80, 0x33]);

    test('分片喂入也能拼出 NAL', () {
      final parser = AnnexBParser();
      final stream = Uint8List.fromList([...sps, ...pps, ...idr, ...pFrame]);
      final nals = <H264Nal>[];
      for (var i = 0; i < stream.length; i += 3) {
        final end = i + 3 > stream.length ? stream.length : i + 3;
        nals.addAll(parser.feed(Uint8List.sublistView(stream, i, end)));
      }
      // 最后一个 NAL 未结束，留在缓冲
      expect(nals.map((n) => n.type), [7, 8, 5]);
    });

    test('sequence header + 关键帧 tag', () {
      final parser = AnnexBParser();
      final muxer = H264FlvMuxer();
      final stream =
          Uint8List.fromList([...sps, ...pps, ...idr, ...pFrame, ...idr]);
      final tags = muxer.feedNals(parser.feed(stream), 0);
      // seq header + IDR 帧（P 帧到来时吐出）
      expect(tags.length, 2);
      expect(tags[0].payload[0], 0x17);
      expect(tags[0].payload[1], 0x00); // AVC sequence header
      expect(tags[1].payload[0], 0x17); // keyframe
      expect(tags[1].payload[1], 0x01);
      final rest = muxer.flush(100);
      expect(rest.length, 1);
      expect(rest[0].payload[0], 0x27); // P 帧
    });

    test('没拿到 SPS/PPS 前的 slice 被丢弃', () {
      final parser = AnnexBParser();
      final muxer = H264FlvMuxer();
      final stream = Uint8List.fromList([...idr, ...pFrame, ...idr]);
      final tags = muxer.feedNals(parser.feed(stream), 0);
      expect(tags, isEmpty);
    });

    test('sliceStartsFrame 判定', () {
      expect(sliceStartsFrame(Uint8List.fromList([5, 0x80])), isTrue);
      // first_mb_in_slice ue(v)=1 → 010
      expect(sliceStartsFrame(Uint8List.fromList([1, 0x40])), isFalse);
    });
  });

  group('AdtsParser + AacFlvMuxer', () {
    Uint8List adtsFrame() {
      // AAC LC, 44.1kHz (index 4), stereo, frameLength 11, 无 CRC
      final header = [0xFF, 0xF1, 0x50, 0x80, 0x01, 0x7F, 0xFC]; // frameLength=11
      return Uint8List.fromList([...header, 1, 2, 3, 4]);
    }

    test('解析帧并生成 sequence header', () {
      final parser = AdtsParser();
      final frames = parser.feed(Uint8List.fromList(
          [0x00, 0x11, ...adtsFrame(), ...adtsFrame()]));
      expect(frames.length, 2);
      expect(frames[0].profile, 1);
      expect(frames[0].sampleRateIndex, 4);
      expect(frames[0].channels, 2);
      expect(frames[0].data, [1, 2, 3, 4]);

      final muxer = AacFlvMuxer();
      final tags = muxer.feedFrame(frames[0], 0);
      expect(tags.length, 2);
      expect(tags[0].payload, [0xAF, 0x00, 0x12, 0x10]); // ASC: LC/44.1k/stereo
      expect(tags[1].payload.sublist(0, 2), [0xAF, 0x01]);
      // 第二帧不再发 sequence header
      expect(muxer.feedFrame(frames[1], 23).length, 1);
    });
  });

  group('TsDemuxer', () {
    test('PAT/PMT/PES 拆出音视频帧与时间戳', () {
      final demuxer = TsDemuxer();
      final ts = Uint8List.fromList([
        ..._patPacket(),
        ..._pmtPacket(),
        ..._pesPackets(0x101, 0xE0, 90000, 90000,
            [0, 0, 0, 1, 7, 0x64, 0, 0x1F, 0, 0, 0, 1, 5, 0x80]),
        ..._pesPackets(0x102, 0xC0, 93600, null,
            [0xFF, 0xF1, 0x50, 0x80, 0x01, 0x7F, 0xFC, 1, 2, 3, 4]),
        // 下一个视频 PES 触发上一个吐出
        ..._pesPackets(0x101, 0xE0, 96300, 96300, [0, 0, 0, 1, 1, 0x80]),
      ]);
      final frames = demuxer.feed(ts);
      expect(demuxer.hasVideo, isTrue);
      expect(demuxer.hasAudio, isTrue);
      // PES 长度收齐即吐出：三帧都在 feed 内完成
      expect(frames.length, 3);
      expect(frames[0].kind, TsStreamKind.video);
      expect(frames[0].ptsMs, 0);
      expect(frames[1].kind, TsStreamKind.audio);
      expect(frames[1].ptsMs, 40); // (93600-90000)/90
      expect(frames[2].kind, TsStreamKind.video);
      expect(frames[2].ptsMs, 70);
      expect(demuxer.flush(), isEmpty);
    });
  });

  group('clip window', () {
    test('从尾部累加覆盖目标秒数', () {
      expect(selectClipWindowStart([6, 6, 6, 6], 13), 1);
      expect(selectClipWindowStart([6, 6, 6, 6], 60), 0);
      expect(selectClipWindowStart([], 60), 0);
      expect(clipWindowSeconds([6, 6, 6, 6], 1), 18);
      // 时长未知按 6 秒估算
      expect(selectClipWindowStart([0, 0, 0], 13), 0);
    });

    test('EXTINF 时长被解析', () {
      final playlist = parseMediaPlaylist(
        '#EXTM3U\n#EXT-X-MEDIA-SEQUENCE:10\n#EXTINF:6.006,\na.ts\n'
        '#EXTINF:4.5,\nb.ts\n',
        'https://h/live/index.m3u8',
      );
      expect(playlist.segments[0].durationSec, closeTo(6.006, 0.001));
      expect(playlist.segments[1].durationSec, 4.5);
      expect(playlist.segments[1].sequence, 11);
    });
  });
}

// —— 合成 TS 包 ——

Uint8List _tsPacket(int pid, List<int> payload, {bool start = true}) {
  final packet = Uint8List(188)..fillRange(0, 188, 0xFF);
  packet[0] = 0x47;
  packet[1] = (start ? 0x40 : 0x00) | ((pid >> 8) & 0x1F);
  packet[2] = pid & 0xFF;
  packet[3] = 0x10; // adaptation=01（只有载荷）
  packet.setRange(4, 4 + payload.length, payload);
  return packet;
}

Uint8List _patPacket() {
  // pointer 0, table_id 0, section_length 13, tsid 1, flags, program 1 → PMT pid 0x1000
  return _tsPacket(0, [
    0x00, 0x00, 0xB0, 0x0D, 0x00, 0x01, 0xC1, 0x00, 0x00,
    0x00, 0x01, 0xF0, 0x00, // program 1, pmt pid 0x1000
    0x00, 0x00, 0x00, 0x00, // CRC（解复用不校验）
  ]);
}

Uint8List _pmtPacket() {
  // table_id 2, section_length 23, program 1, PCR pid 0x101, program_info 0
  // stream 0x1B pid 0x101, stream 0x0F pid 0x102
  return _tsPacket(0x1000, [
    0x00, 0x02, 0xB0, 0x17, 0x00, 0x01, 0xC1, 0x00, 0x00,
    0xE1, 0x01, 0xF0, 0x00,
    0x1B, 0xE1, 0x01, 0xF0, 0x00,
    0x0F, 0xE1, 0x02, 0xF0, 0x00,
    0x00, 0x00, 0x00, 0x00,
  ]);
}

List<int> _pesTimestamp(int marker, int value) {
  return [
    (marker << 4) | (((value >> 30) & 0x07) << 1) | 1,
    (value >> 22) & 0xFF,
    (((value >> 15) & 0x7F) << 1) | 1,
    (value >> 7) & 0xFF,
    ((value & 0x7F) << 1) | 1,
  ];
}

Uint8List _pesPackets(
    int pid, int streamId, int pts, int? dts, List<int> payload) {
  final header = <int>[
    0, 0, 1, streamId,
    ((3 + (dts != null ? 10 : 5) + payload.length) >> 8) & 0xFF,
    (3 + (dts != null ? 10 : 5) + payload.length) & 0xFF,
    0x80, // '10' flags
    dts != null ? 0xC0 : 0x80, // PTS+DTS / PTS only
    dts != null ? 10 : 5, // header data length
    ..._pesTimestamp(dts != null ? 3 : 2, pts),
    if (dts != null) ..._pesTimestamp(1, dts),
  ];
  return _tsPacket(pid, [...header, ...payload]);
}
